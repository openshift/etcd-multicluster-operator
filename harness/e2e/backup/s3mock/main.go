// Command s3mock is the in-cluster S3-compatible test server of the #6
// backup/restore e2e suite (ADR-0055): a deliberately tiny, in-memory,
// path-style object store covering exactly the surface the suite
// exercises —
//
//   - PUT /{bucket}/{key}:    stores the object bytes (the control
//     operator's backup-upload subcommand uploads etcd snapshots here
//     with the aws-sdk-go-v2 S3 client, path-style, custom endpoint)
//   - GET /{bucket}/{key}:    returns the stored bytes, or the S3 XML
//     NoSuchKey error document (what a failed presigned download must
//     fail closed on, member-operator gate script); a query string
//     carrying X-Amz-Signature — a SigV4 presigned restore URL, minted
//     by the control operator — is accepted only when the signature is
//     non-empty
//   - HEAD /{bucket}/{key}:   size probe of the same object
//   - GET /{bucket}?list-type=2&prefix=...: ListObjectsV2 XML, the
//     retention pruner's listing
//   - DELETE /{bucket}/{key}: the retention pruner's delete
//   - GET /healthz:           the suite's readiness probe
//
// Stdlib only: the server carries no third-party dependency, so the
// harness never pulls a real MinIO or a docker.io image (the image gate
// would reject one) — it builds from the same digest-pinned Red Hat UBI9
// base as the VIP and oracle images and runs as an unprivileged
// Deployment on the management cluster. Signatures are NOT verified: the
// suite proves the presigning pipeline produced a signed URL, not that
// AWS accepted it.
package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/xml"
	"flag"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"sort"
	"strings"
	"sync"
	"time"
)

// s3Namespace is the S3 XML namespace real S3 documents carry; the SDK
// parsers accept either form but the wire format keeps the familiar one.
const s3Namespace = "http://s3.amazonaws.com/doc/2006-03-01/"

// s3TimeFormat is S3's timestamp shape — RFC3339 with millisecond
// precision — which the SDK's S3 time parser reads back.
const s3TimeFormat = "2006-01-02T15:04:05.000Z"

// object is one stored object: its bytes and the time it was written
// (the retention pruner orders by LastModified).
type object struct {
	data     []byte
	modified time.Time
}

// server is the in-memory store. It is safe for concurrent use: every
// handler takes the lock it needs around the map operations.
type server struct {
	mu      sync.RWMutex
	objects map[string]object // "bucket/key" -> object
}

func newServer() *server {
	return &server{objects: map[string]object{}}
}

// listResult is the wire shape of a ListObjectsV2 response. The tag
// carries S3's namespace so the document is byte-shaped like real S3's.
type listResult struct {
	XMLName     xml.Name  `xml:"ListBucketResult"`
	Name        string    `xml:"Name"`
	Prefix      string    `xml:"Prefix"`
	KeyCount    int       `xml:"KeyCount"`
	MaxKeys     int       `xml:"MaxKeys"`
	IsTruncated bool      `xml:"IsTruncated"`
	Contents    []content `xml:"Contents"`
	XMLNS       string    `xml:"xmlns,attr"`
}

type content struct {
	Key          string `xml:"Key"`
	LastModified string `xml:"LastModified"`
	ETag         string `xml:"ETag"`
	Size         int    `xml:"Size"`
	StorageClass string `xml:"StorageClass"`
}

// s3Error is the wire shape of an S3 error document, namespace included.
type s3Error struct {
	XMLName   xml.Name `xml:"Error"`
	XMLNS     string   `xml:"xmlns,attr"`
	Code      string   `xml:"Code"`
	Message   string   `xml:"Message"`
	Key       string   `xml:"Key,omitempty"`
	RequestID string   `xml:"RequestID"`
}

func (s *server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	path := strings.Trim(r.URL.Path, "/")
	switch {
	case path == "healthz" && r.Method == http.MethodGet:
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		_, _ = io.WriteString(w, "ok")
	case path == "":
		s.writeError(w, r, http.StatusNotFound, "NoSuchBucket", "no bucket named", "")
	case !strings.Contains(path, "/"):
		s.serveList(w, r, path)
	default:
		s.serveObject(w, r, path)
	}
}

// serveList answers the bucket-level GET of ListObjectsV2: every stored
// key of the bucket whose key carries the prefix, in lexicographic key
// order (S3's order; the pruner re-sorts by LastModified itself).
// Continuation tokens are not paged through: the answer is always the
// whole, untruncated result, which the SDK reads with
// IsTruncated=false and no continuation.
func (s *server) serveList(w http.ResponseWriter, r *http.Request, bucket string) {
	if r.Method != http.MethodGet {
		s.writeError(w, r, http.StatusMethodNotAllowed, "MethodNotAllowed", "only GET lists a bucket", "")
		return
	}
	prefix := r.URL.Query().Get("prefix")
	s.mu.RLock()
	var contents []content
	for id, obj := range s.objects {
		bucketName, key, ok := splitID(id)
		if !ok || bucketName != bucket || !strings.HasPrefix(key, prefix) {
			continue
		}
		contents = append(contents, content{
			Key:          key,
			LastModified: obj.modified.UTC().Format(s3TimeFormat),
			ETag:         etag(obj.data),
			Size:         len(obj.data),
			StorageClass: "STANDARD",
		})
	}
	s.mu.RUnlock()
	sort.Slice(contents, func(i, j int) bool { return contents[i].Key < contents[j].Key })
	result := listResult{
		XMLNS:       s3Namespace,
		Name:        bucket,
		Prefix:      prefix,
		KeyCount:    len(contents),
		MaxKeys:     1000,
		IsTruncated: false,
		Contents:    contents,
	}
	body, err := xml.Marshal(result)
	if err != nil {
		s.writeError(w, r, http.StatusInternalServerError, "InternalError", err.Error(), "")
		return
	}
	w.Header().Set("Content-Type", "application/xml")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte(xml.Header))
	_, _ = w.Write(body)
}

// serveObject answers the object-level requests: PUT stores, GET and
// HEAD read, DELETE removes. The key is everything after the first
// slash, so keys containing slashes (the snapshot layout
// <prefix>/<fleetID>/<ts>.db) store and list as written.
func (s *server) serveObject(w http.ResponseWriter, r *http.Request, path string) {
	bucket, key, ok := splitID(path)
	if !ok {
		s.writeError(w, r, http.StatusBadRequest, "InvalidRequest", "no object key in the request path", path)
		return
	}
	id := bucket + "/" + key
	switch r.Method {
	case http.MethodPut:
		body, err := io.ReadAll(r.Body)
		if err != nil {
			s.writeError(w, r, http.StatusBadRequest, "InvalidRequest", "reading the request body: "+err.Error(), key)
			return
		}
		s.mu.Lock()
		s.objects[id] = object{data: body, modified: time.Now()}
		s.mu.Unlock()
		w.Header().Set("ETag", etag(body))
		w.WriteHeader(http.StatusOK)
	case http.MethodGet, http.MethodHead:
		// A presigned restore URL carries its SigV4 signature in the
		// query string; an empty signature means the presigning
		// pipeline produced a broken URL, which the suite must see —
		// not silently serve.
		if q := r.URL.Query(); q.Has("X-Amz-Signature") && q.Get("X-Amz-Signature") == "" {
			s.writeError(w, r, http.StatusForbidden, "AccessDenied", "the X-Amz-Signature query parameter is empty", key)
			return
		}
		s.mu.RLock()
		obj, found := s.objects[id]
		s.mu.RUnlock()
		if !found {
			s.writeError(w, r, http.StatusNotFound, "NoSuchKey", "The specified key does not exist.", key)
			return
		}
		w.Header().Set("ETag", etag(obj.data))
		w.Header().Set("Last-Modified", obj.modified.UTC().Format(http.TimeFormat))
		w.Header().Set("Content-Type", "application/octet-stream")
		w.Header().Set("Content-Length", fmt.Sprintf("%d", len(obj.data)))
		w.WriteHeader(http.StatusOK)
		if r.Method == http.MethodGet {
			_, _ = w.Write(obj.data)
		}
	case http.MethodDelete:
		s.mu.Lock()
		delete(s.objects, id)
		s.mu.Unlock()
		w.WriteHeader(http.StatusNoContent)
	default:
		s.writeError(w, r, http.StatusMethodNotAllowed, "MethodNotAllowed", "unsupported method "+r.Method, key)
	}
}

// writeError emits an S3 XML error document. For HEAD requests the body
// is dropped by net/http, leaving the status code as the verdict.
func (s *server) writeError(w http.ResponseWriter, r *http.Request, status int, code, message, key string) {
	body, err := xml.Marshal(s3Error{
		XMLNS:     s3Namespace,
		Code:      code,
		Message:   message,
		Key:       key,
		RequestID: "s3mock",
	})
	if err != nil {
		http.Error(w, message, status)
		return
	}
	w.Header().Set("Content-Type", "application/xml")
	w.WriteHeader(status)
	if r.Method != http.MethodHead {
		_, _ = w.Write([]byte(xml.Header))
		_, _ = w.Write(body)
	}
}

// splitID splits a store id (or request path) into its bucket and key.
func splitID(id string) (bucket, key string, ok bool) {
	bucket, key, found := strings.Cut(id, "/")
	if !found || bucket == "" || key == "" {
		return "", "", false
	}
	return bucket, key, true
}

// etag returns the quoted hex SHA-256 of data, S3's quoted-ETag shape.
func etag(data []byte) string {
	sum := sha256.Sum256(data)
	return `"` + hex.EncodeToString(sum[:]) + `"`
}

func main() {
	addr := flag.String("addr", ":9000", "address to listen on")
	flag.Parse()
	log.Printf("s3mock listening on %s", *addr)
	if err := http.ListenAndServe(*addr, newServer()); err != nil {
		fmt.Fprintln(os.Stderr, "s3mock:", err)
		os.Exit(1)
	}
}
