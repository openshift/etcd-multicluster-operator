// Command oracle measures what #17 must prove: that a kube-apiserver
// whose only storage is the quorum VIP keeps serving — no failed
// writes, no watch data gaps — while members are updated, replaced and
// killed underneath it (ADR-0022). Three probes run concurrently
// against one consumer apiserver until SIGTERM:
//
//   - writer:    create/update ConfigMap probe-<n> every 100ms,
//     recording latency, the acked resourceVersion and
//     failures
//   - watcher:   a client-go watch with bookmarks. Every watch
//     termination is re-established from the last-seen
//     resourceVersion when the server still has that
//     history (replay — no gap); when it does not, from a
//     fresh list — the gap-risk path, checked against the
//     data itself
//   - readiness: authenticated /readyz poll at 1Hz, tracking the
//     longest non-ready stretch
//
// On SIGTERM it prints one summary line per probe and writes the same
// numbers as JSON to -output, which the e2e suite asserts on. The
// durable-gap oracle: a write the apiserver acknowledged is a data gap
// if it appears in neither the watch event log nor the final list.
package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"math"
	"net/http"
	"os"
	"os/signal"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/watch"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/clientcmd"
)

// summary is the JSON contract between the oracle and the e2e suite;
// consumer-side assertions read these keys.
type summary struct {
	Writes        int     `json:"writes"`
	Failures      int     `json:"failures"`
	LastAcked     int     `json:"last_acked"`
	P50Ms         float64 `json:"p50_ms"`
	P99Ms         float64 `json:"p99_ms"`
	WatchEvents   int     `json:"watch_events"`
	WatchRestarts int     `json:"watch_restarts"`
	WatchRelists  int     `json:"watch_relists"`
	MaxRestartMs  int64   `json:"max_restart_ms"`
	DataGaps      int     `json:"data_gaps"`
	MaxUnreadyMs  int64   `json:"max_unready_ms"`
}

// oracle is the mutex-guarded state shared by the three probes.
type oracle struct {
	mu sync.Mutex

	writes   int            // writes the apiserver acknowledged
	failures int            // writes that returned an error
	lastAck  int            // highest acknowledged probe sequence
	latency  []float64      // acknowledged write latencies, milliseconds
	ackedRV  map[int]uint64 // probe sequence -> revision it was acked at

	watchEvents   int          // Added/Modified/Deleted events observed
	watchRestarts int          // established watches that terminated
	watchRelists  int          // terminations resumed from a fresh list
	maxRestartMs  int64        // longest termination -> first-event stretch
	observed      map[int]bool // probe sequences seen via watch events
	listed        map[int]bool // probe sequences seen via a list

	maxUnreadyMs int64 // longest consecutive non-ready stretch
}

func newOracle() *oracle {
	return &oracle{
		ackedRV:  map[int]uint64{},
		observed: map[int]bool{},
		listed:   map[int]bool{},
	}
}

func (o *oracle) recordWrite(seq int, rv uint64, ms float64) {
	o.mu.Lock()
	defer o.mu.Unlock()
	o.writes++
	o.lastAck = seq
	o.latency = append(o.latency, ms)
	o.ackedRV[seq] = rv
}

func (o *oracle) recordFailure() {
	o.mu.Lock()
	defer o.mu.Unlock()
	o.failures++
}

func (o *oracle) recordEvent(seq int, isProbe bool) {
	o.mu.Lock()
	defer o.mu.Unlock()
	o.watchEvents++
	if isProbe {
		o.observed[seq] = true
	}
}

func (o *oracle) recordRestart() {
	o.mu.Lock()
	defer o.mu.Unlock()
	o.watchRestarts++
}

func (o *oracle) recordRestartDone(d time.Duration) {
	o.mu.Lock()
	defer o.mu.Unlock()
	if ms := d.Milliseconds(); ms > o.maxRestartMs {
		o.maxRestartMs = ms
	}
}

// recordList folds a list's probe contents into the gap accounting.
// Relists are counted separately: they are the resume path that can
// lose events, which the watch-event log alone cannot cover.
func (o *oracle) recordList(items []corev1.ConfigMap, relist bool) {
	o.mu.Lock()
	defer o.mu.Unlock()
	if relist {
		o.watchRelists++
	}
	for i := range items {
		if seq, ok := probeSeq(items[i].Name); ok {
			o.listed[seq] = true
		}
	}
}

func (o *oracle) recordUnready(d time.Duration) {
	o.mu.Lock()
	defer o.mu.Unlock()
	if ms := d.Milliseconds(); ms > o.maxUnreadyMs {
		o.maxUnreadyMs = ms
	}
}

// summarize computes the durable-gap count: acknowledged writes that
// appear in neither the watch event log nor any list.
func (o *oracle) summarize() summary {
	o.mu.Lock()
	defer o.mu.Unlock()
	s := summary{
		Writes:        o.writes,
		Failures:      o.failures,
		LastAcked:     o.lastAck,
		P50Ms:         percentile(o.latency, 0.50),
		P99Ms:         percentile(o.latency, 0.99),
		WatchEvents:   o.watchEvents,
		WatchRestarts: o.watchRestarts,
		WatchRelists:  o.watchRelists,
		MaxRestartMs:  o.maxRestartMs,
		MaxUnreadyMs:  o.maxUnreadyMs,
	}
	for seq := range o.ackedRV {
		if !o.observed[seq] && !o.listed[seq] {
			s.DataGaps++
		}
	}
	return s
}

// percentile returns the nearest-rank percentile of ms, in milliseconds.
func percentile(ms []float64, p float64) float64 {
	if len(ms) == 0 {
		return 0
	}
	s := append([]float64(nil), ms...)
	sort.Float64s(s)
	rank := int(math.Ceil(p * float64(len(s))))
	if rank < 1 {
		rank = 1
	}
	return s[rank-1]
}

// runWriter creates ConfigMap probe-<seq> every interval and records
// the apiserver's acknowledgement (revision + latency) or the failure.
// No retries: a failed write is the measurement.
func runWriter(ctx context.Context, cs *kubernetes.Clientset, namespace string, interval time.Duration, o *oracle) {
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	seq := 0
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
		seq++
		name := fmt.Sprintf("probe-%d", seq)
		start := time.Now()
		rv, err := writeProbe(ctx, cs, namespace, name, seq)
		if err != nil {
			if ctx.Err() != nil {
				// shutdown raced the in-flight write; not a measurement
				return
			}
			o.recordFailure()
			log.Printf("writer: probe-%d failed: %v", seq, err)
			continue
		}
		o.recordWrite(seq, rv, float64(time.Since(start).Microseconds())/1000)
	}
}

// writeProbe creates the ConfigMap, falling back to an update when a
// previous oracle run already created it.
func writeProbe(ctx context.Context, cs *kubernetes.Clientset, namespace, name string, seq int) (uint64, error) {
	probe := &corev1.ConfigMap{
		ObjectMeta: metav1.ObjectMeta{
			Name:      name,
			Namespace: namespace,
			// lets the suite delete the probes between churn acts
			// (collection delete through the consumer's own API)
			Labels: map[string]string{"etcd-multicluster.managed.openshift.io/oracle-probe": "true"},
		},
		Data: map[string]string{"seq": strconv.Itoa(seq), "ts": time.Now().UTC().Format(time.RFC3339Nano)},
	}
	out, err := cs.CoreV1().ConfigMaps(namespace).Create(ctx, probe, metav1.CreateOptions{})
	if err == nil {
		return parseRV(out.ResourceVersion), nil
	}
	if !apierrors.IsAlreadyExists(err) {
		return 0, err
	}
	existing, err := cs.CoreV1().ConfigMaps(namespace).Get(ctx, name, metav1.GetOptions{})
	if err != nil {
		return 0, err
	}
	existing.Data = probe.Data
	// carry the label so probes left unlabeled by an older oracle run
	// still match the suite's collection delete
	existing.Labels = probe.Labels
	out, err = cs.CoreV1().ConfigMaps(namespace).Update(ctx, existing, metav1.UpdateOptions{})
	if err != nil {
		return 0, err
	}
	return parseRV(out.ResourceVersion), nil
}

// runWatcher holds a watch on the probe namespace. A terminated watch
// is re-established from the last-seen revision, which replays the
// missed events; when that history is compacted the watcher falls back
// to a fresh list and continues from there — the resume path that can
// lose events, and the one the gap accounting exists to detect.
func runWatcher(ctx context.Context, cs *kubernetes.Clientset, namespace string, o *oracle) {
	var (
		lastRV       string
		restarting   bool // a watch terminated; its restart window is open
		restartStart time.Time
	)
	for ctx.Err() == nil {
		opts := metav1.ListOptions{Watch: true, AllowWatchBookmarks: true}
		if lastRV != "" {
			opts.ResourceVersion = lastRV
		}
		w, err := cs.CoreV1().ConfigMaps(namespace).Watch(ctx, opts)
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			if apierrors.IsResourceExpired(err) {
				if rv, lerr := relist(ctx, cs, namespace, o); lerr == nil {
					lastRV = rv
					continue
				}
			}
			// Consumer unreachable while re-establishing; the wait
			// counts toward the open restart's duration.
			time.Sleep(200 * time.Millisecond)
			continue
		}
		expired := false
		for ev := range w.ResultChan() {
			if ctx.Err() != nil {
				break
			}
			switch ev.Type {
			case watch.Added, watch.Modified, watch.Deleted:
				if cm, ok := ev.Object.(*corev1.ConfigMap); ok {
					seq, isProbe := probeSeq(cm.Name)
					o.recordEvent(seq, isProbe)
					lastRV = cm.ResourceVersion
				}
			case watch.Bookmark:
				if cm, ok := ev.Object.(*corev1.ConfigMap); ok {
					// keeps the resume point fresh without replaying
					lastRV = cm.ResourceVersion
				}
			case watch.Error:
				if status, ok := ev.Object.(*metav1.Status); ok && status.Code == http.StatusGone {
					expired = true
				} else {
					log.Printf("watcher: error event: %v", ev.Object)
				}
			}
			if restarting {
				// first delivery after the terminated watch closes the
				// restart window
				restarting = false
				o.recordRestartDone(time.Since(restartStart))
			}
		}
		w.Stop()
		if ctx.Err() != nil {
			return
		}
		// The established watch terminated while the run continues:
		// record the restart and re-establish above.
		restarting = true
		restartStart = time.Now()
		o.recordRestart()
		if expired {
			if rv, lerr := relist(ctx, cs, namespace, o); lerr == nil {
				lastRV = rv
			}
		}
	}
}

// relist recovers from a compacted resume point: read the current
// state, fold its probe contents into the gap accounting, and return
// the revision to continue watching from.
func relist(ctx context.Context, cs *kubernetes.Clientset, namespace string, o *oracle) (string, error) {
	list, err := cs.CoreV1().ConfigMaps(namespace).List(ctx, metav1.ListOptions{})
	if err != nil {
		return "", err
	}
	o.recordList(list.Items, true)
	return list.ResourceVersion, nil
}

// runReadiness polls the consumer's /readyz once per second and tracks
// the longest non-ready stretch. The consumer runs
// --authorization-mode=AlwaysAllow, which disables anonymous auth, so
// the poll authenticates with the kubeconfig's client certificate;
// /readyz answers 200 only when every check — including etcd — passes.
func runReadiness(ctx context.Context, cfg *rest.Config, o *oracle) {
	client, err := rest.HTTPClientFor(cfg)
	if err != nil {
		log.Fatalf("readiness: http client: %v", err)
	}
	url := strings.TrimSuffix(cfg.Host, "/") + "/readyz"
	var unreadyStart time.Time
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			if !unreadyStart.IsZero() {
				o.recordUnready(time.Since(unreadyStart))
			}
			return
		case <-ticker.C:
		}
		ready := false
		if resp, err := client.Get(url); err == nil {
			_, _ = io.Copy(io.Discard, resp.Body)
			_ = resp.Body.Close()
			ready = resp.StatusCode == http.StatusOK
		}
		switch {
		case ready && !unreadyStart.IsZero():
			o.recordUnready(time.Since(unreadyStart))
			unreadyStart = time.Time{}
		case !ready && unreadyStart.IsZero():
			unreadyStart = time.Now()
		}
	}
}

// probeSeq extracts the sequence number from a probe object name.
func probeSeq(name string) (int, bool) {
	if !strings.HasPrefix(name, "probe-") {
		return 0, false
	}
	n, err := strconv.Atoi(strings.TrimPrefix(name, "probe-"))
	if err != nil {
		return 0, false
	}
	return n, true
}

// parseRV returns the etcd revision a resourceVersion carries, or 0
// when it is not numeric.
func parseRV(rv string) uint64 {
	n, _ := strconv.ParseUint(rv, 10, 64)
	return n
}

func main() {
	var (
		kubeconfig  = flag.String("kubeconfig", os.Getenv("KUBECONFIG"), "kubeconfig holding credentials the consumer apiserver accepts")
		kubeContext = flag.String("context", "kind-mgmt", "kubeconfig context to take credentials and CA from")
		server      = flag.String("server", "", "consumer apiserver URL, e.g. https://10.89.1.2:6444 (required)")
		namespace   = flag.String("namespace", "default", "namespace to write and watch probes in")
		interval    = flag.Duration("interval", 100*time.Millisecond, "probe write interval")
		output      = flag.String("output", "oracle-summary.json", "JSON summary output path")
	)
	flag.Parse()
	if *server == "" {
		log.Fatal("-server is required")
	}

	// Credentials and CA come from the management context: the consumer
	// trusts the same CA (--client-ca-file) and AlwaysAllow authorizes
	// the admin identity. Only the endpoint is swapped for -server.
	cfg, err := clientcmd.NewNonInteractiveDeferredLoadingClientConfig(
		&clientcmd.ClientConfigLoadingRules{ExplicitPath: *kubeconfig},
		&clientcmd.ConfigOverrides{CurrentContext: *kubeContext},
	).ClientConfig()
	if err != nil {
		log.Fatalf("load kubeconfig %s: %v", *kubeconfig, err)
	}
	cfg.Host = *server
	// Saturate the VIP, not the client: the rest.Config defaults to
	// 5 QPS / burst 10, which rate-limits the oracle itself to ~200ms
	// per request and drowns the signal being measured.
	cfg.QPS = 200
	cfg.Burst = 400

	cs, err := kubernetes.NewForConfig(cfg)
	if err != nil {
		log.Fatalf("clientset: %v", err)
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()

	o := newOracle()
	var wg sync.WaitGroup
	wg.Add(3)
	go func() { defer wg.Done(); runWriter(ctx, cs, *namespace, *interval, o) }()
	go func() { defer wg.Done(); runWatcher(ctx, cs, *namespace, o) }()
	go func() { defer wg.Done(); runReadiness(ctx, cfg, o) }()
	wg.Wait()

	// Final presence check: fold the current object list into the gap
	// accounting so probes acknowledged during a still-open restart
	// window are judged on the data, not the event log alone.
	listCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if list, err := cs.CoreV1().ConfigMaps(*namespace).List(listCtx, metav1.ListOptions{}); err != nil {
		log.Printf("final list failed (gap accounting falls back to watch events): %v", err)
	} else {
		o.recordList(list.Items, false)
	}

	s := o.summarize()
	log.Printf("writer:    writes=%d failures=%d last_acked=%d p50=%.1fms p99=%.1fms",
		s.Writes, s.Failures, s.LastAcked, s.P50Ms, s.P99Ms)
	log.Printf("watcher:   watch_events=%d watch_restarts=%d watch_relists=%d max_restart_ms=%d data_gaps=%d",
		s.WatchEvents, s.WatchRestarts, s.WatchRelists, s.MaxRestartMs, s.DataGaps)
	log.Printf("readiness: max_unready_ms=%d", s.MaxUnreadyMs)
	blob, err := json.MarshalIndent(s, "", "  ")
	if err != nil {
		log.Fatalf("marshal summary: %v", err)
	}
	if err := os.WriteFile(*output, blob, 0o644); err != nil {
		log.Fatalf("write summary %s: %v", *output, err)
	}
	log.Printf("summary written to %s", *output)
}
