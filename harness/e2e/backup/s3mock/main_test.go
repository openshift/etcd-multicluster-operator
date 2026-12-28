package main

import (
	"bytes"
	"encoding/xml"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
)

// newTestServer returns a fresh in-memory server behind an httptest
// listener, plus its client (which never follows redirects and reads
// bodies unbodied, like the SDK does).
func newTestServer(t *testing.T) (*httptest.Server, *http.Client) {
	t.Helper()
	ts := httptest.NewServer(newServer())
	t.Cleanup(ts.Close)
	return ts, &http.Client{}
}

func TestHealthz(t *testing.T) {
	ts, client := newTestServer(t)
	resp, err := client.Get(ts.URL + "/healthz")
	if err != nil {
		t.Fatalf("get /healthz: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("healthz status = %d, want 200", resp.StatusCode)
	}
	body, _ := io.ReadAll(resp.Body)
	if string(body) != "ok" {
		t.Fatalf("healthz body = %q, want ok", body)
	}
}

// TestObjectRoundtrip proves the exact cycle the backup suite runs: an
// etcd snapshot is PUT (uploaded), GET (read back), HEAD (sized) and
// DELETE'd, with the ETag and Content-Length contracts intact.
func TestObjectRoundtrip(t *testing.T) {
	ts, client := newTestServer(t)
	snapshot := []byte("an etcd v3 snapshot db blob")

	req, err := http.NewRequest(http.MethodPut, ts.URL+"/backups/e2e/fleet1/1712345678.db", bytes.NewReader(snapshot))
	if err != nil {
		t.Fatal(err)
	}
	resp, err := client.Do(req)
	if err != nil {
		t.Fatalf("put: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("put status = %d, want 200", resp.StatusCode)
	}
	if resp.Header.Get("ETag") == "" {
		t.Fatal("put returned no ETag")
	}

	resp, err = client.Get(ts.URL + "/backups/e2e/fleet1/1712345678.db")
	if err != nil {
		t.Fatalf("get: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("get status = %d, want 200", resp.StatusCode)
	}
	got, _ := io.ReadAll(resp.Body)
	if !bytes.Equal(got, snapshot) {
		t.Fatalf("get returned %q, want %q", got, snapshot)
	}

	// The presigned restore path: the same GET with a SigV4 query string.
	resp, err = client.Get(ts.URL + "/backups/e2e/fleet1/1712345678.db?X-Amz-Signature=abc123")
	if err != nil {
		t.Fatalf("presigned get: %v", err)
	}
	got, _ = io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK || !bytes.Equal(got, snapshot) {
		t.Fatalf("presigned get = (%d, %q), want (200, %q)", resp.StatusCode, got, snapshot)
	}

	resp, err = client.Head(ts.URL + "/backups/e2e/fleet1/1712345678.db")
	if err != nil {
		t.Fatalf("head: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("head status = %d, want 200", resp.StatusCode)
	}
	if resp.Header.Get("Content-Length") != fmt.Sprintf("%d", len(snapshot)) {
		t.Fatalf("head Content-Length = %q, want %d", resp.Header.Get("Content-Length"), len(snapshot))
	}

	req, err = http.NewRequest(http.MethodDelete, ts.URL+"/backups/e2e/fleet1/1712345678.db", nil)
	if err != nil {
		t.Fatal(err)
	}
	resp, err = client.Do(req)
	if err != nil {
		t.Fatalf("delete: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("delete status = %d, want 204", resp.StatusCode)
	}

	resp, err = client.Get(ts.URL + "/backups/e2e/fleet1/1712345678.db")
	if err != nil {
		t.Fatalf("get after delete: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("get after delete status = %d, want 404", resp.StatusCode)
	}
}

// TestGetNoSuchKeyDocument pins the XML error shape the member gate
// script fails closed on: a download that returns a 404 must carry an
// S3 XML document starting with <?xml.
func TestGetNoSuchKeyDocument(t *testing.T) {
	ts, client := newTestServer(t)
	resp, err := client.Get(ts.URL + "/backups/e2e/fleet1/missing.db")
	if err != nil {
		t.Fatalf("get: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("status = %d, want 404", resp.StatusCode)
	}
	body, _ := io.ReadAll(resp.Body)
	if !bytes.HasPrefix(bytes.TrimSpace(body), []byte("<?xml")) {
		t.Fatalf("404 body is not an XML document: %q", body)
	}
	var doc s3Error
	if err := xml.Unmarshal(body, &doc); err != nil {
		t.Fatalf("404 body does not parse as an S3 error: %v", err)
	}
	if doc.Code != "NoSuchKey" {
		t.Fatalf("error code = %q, want NoSuchKey", doc.Code)
	}
	if !strings.Contains(doc.Message, "does not exist") {
		t.Fatalf("error message = %q", doc.Message)
	}
}

// TestEmptyPresignRejected proves the one signature assertion the suite
// depends on: a URL whose query string names X-Amz-Signature but carries
// it empty is refused, so a broken presigning pipeline cannot pass as a
// working download.
func TestEmptyPresignRejected(t *testing.T) {
	ts, client := newTestServer(t)
	req, err := http.NewRequest(http.MethodPut, ts.URL+"/backups/seed/one.db", strings.NewReader("seed"))
	if err != nil {
		t.Fatal(err)
	}
	if resp, err := client.Do(req); err != nil {
		t.Fatalf("put: %v", err)
	} else {
		resp.Body.Close()
	}

	resp, err := client.Get(ts.URL + "/backups/seed/one.db?X-Amz-Signature=")
	if err != nil {
		t.Fatalf("get: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("empty-signature status = %d, want 403", resp.StatusCode)
	}
	body, _ := io.ReadAll(resp.Body)
	var doc s3Error
	if err := xml.Unmarshal(body, &doc); err != nil {
		t.Fatalf("403 body does not parse as an S3 error: %v", err)
	}
	if doc.Code != "AccessDenied" {
		t.Fatalf("error code = %q, want AccessDenied", doc.Code)
	}
}

// TestListObjectsV2 proves the retention pruner's listing: keys filter
// by prefix, order lexicographically, and the document parses as the
// SDK's ListBucketResult — namespace, LastModified shape and all.
func TestListObjectsV2(t *testing.T) {
	ts, client := newTestServer(t)
	// Two quorums' snapshot layouts share the bucket; only the prefix's
	// own snapshots may ever appear in a listing.
	keys := []string{
		"e2e/fleet1/1712345678.db",
		"e2e/fleet1/1712345999.db",
		"e2e/fleet2/1712345111.db",
		"other-prefix/fleet1/1712345000.db",
	}
	for i, key := range keys {
		req, err := http.NewRequest(http.MethodPut, ts.URL+"/backups/"+key, strings.NewReader(fmt.Sprintf("blob-%d", i)))
		if err != nil {
			t.Fatal(err)
		}
		if resp, err := client.Do(req); err != nil {
			t.Fatalf("put %s: %v", key, err)
		} else {
			resp.Body.Close()
		}
	}

	resp, err := client.Get(ts.URL + "/backups?list-type=2&prefix=" + url.QueryEscape("e2e/fleet1/"))
	if err != nil {
		t.Fatalf("list: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("list status = %d, want 200", resp.StatusCode)
	}
	body, _ := io.ReadAll(resp.Body)
	var result listResult
	if err := xml.Unmarshal(body, &result); err != nil {
		t.Fatalf("list body does not parse as ListBucketResult: %v\n%s", err, body)
	}
	if !bytes.Contains(body, []byte(s3Namespace)) {
		t.Fatalf("list document carries no S3 namespace: %s", body)
	}
	if result.Name != "backups" || result.Prefix != "e2e/fleet1/" {
		t.Fatalf("name/prefix = %q/%q", result.Name, result.Prefix)
	}
	if result.KeyCount != 2 || len(result.Contents) != 2 {
		t.Fatalf("KeyCount = %d, Contents = %d, want 2/2", result.KeyCount, len(result.Contents))
	}
	if result.IsTruncated {
		t.Fatal("IsTruncated = true, want false")
	}
	wantKeys := []string{"e2e/fleet1/1712345678.db", "e2e/fleet1/1712345999.db"}
	for i, c := range result.Contents {
		if c.Key != wantKeys[i] {
			t.Fatalf("Contents[%d].Key = %q, want %q", i, c.Key, wantKeys[i])
		}
		if c.Size != len("blob-0") && c.Size != len("blob-1") {
			t.Fatalf("Contents[%d].Size = %d", i, c.Size)
		}
		if !strings.HasSuffix(c.LastModified, "Z") || len(c.LastModified) != 24 {
			t.Fatalf("Contents[%d].LastModified = %q, want S3 millisecond form", i, c.LastModified)
		}
		if c.ETag == "" || c.StorageClass != "STANDARD" {
			t.Fatalf("Contents[%d] ETag/StorageClass = %q/%q", i, c.ETag, c.StorageClass)
		}
	}
}

// TestListEmptyPrefix proves the never-backed-up state the suite starts
// from: a listing with no matches answers a valid empty ListBucketResult,
// not an error.
func TestListEmptyPrefix(t *testing.T) {
	ts, client := newTestServer(t)
	resp, err := client.Get(ts.URL + "/no-such-bucket?list-type=2")
	if err != nil {
		t.Fatalf("list: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status = %d, want 200", resp.StatusCode)
	}
	body, _ := io.ReadAll(resp.Body)
	var result listResult
	if err := xml.Unmarshal(body, &result); err != nil {
		t.Fatalf("empty list does not parse: %v", err)
	}
	if result.KeyCount != 0 || len(result.Contents) != 0 || result.IsTruncated {
		t.Fatalf("empty list = %+v", result)
	}
}

// TestDeleteIdempotent proves the pruner's re-run shape: deleting an
// absent key still answers 204, like real S3.
func TestDeleteIdempotent(t *testing.T) {
	ts, client := newTestServer(t)
	req, err := http.NewRequest(http.MethodDelete, ts.URL+"/backups/e2e/fleet1/never.db", nil)
	if err != nil {
		t.Fatal(err)
	}
	resp, err := client.Do(req)
	if err != nil {
		t.Fatalf("delete: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("delete status = %d, want 204", resp.StatusCode)
	}
}

// TestHeadMissingObject proves the size probe of a missing key answers
// 404 (the SDK surfaces the error, the suite reads it as "not uploaded").
func TestHeadMissingObject(t *testing.T) {
	ts, client := newTestServer(t)
	resp, err := client.Head(ts.URL + "/backups/e2e/fleet9/none.db")
	if err != nil {
		t.Fatalf("head: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("head status = %d, want 404", resp.StatusCode)
	}
}

// TestRejectsBucketlessPath proves a degenerate path cannot be stored
// under an empty bucket or key.
func TestRejectsBucketlessPath(t *testing.T) {
	ts, client := newTestServer(t)
	req, err := http.NewRequest(http.MethodPut, ts.URL+"/backups", strings.NewReader("x"))
	if err != nil {
		t.Fatal(err)
	}
	resp, err := client.Do(req)
	if err != nil {
		t.Fatalf("put: %v", err)
	}
	resp.Body.Close()
	// A PUT to the bucket path (no object key) reaches the listing
	// handler, which only answers GET: method not allowed.
	if resp.StatusCode != http.StatusMethodNotAllowed {
		t.Fatalf("bucketless put status = %d, want 405", resp.StatusCode)
	}
}

// TestConcurrentAccess proves the store is safe under the backup Job and
// the suite's curl assertions racing it.
func TestConcurrentAccess(t *testing.T) {
	ts, client := newTestServer(t)
	done := make(chan struct{})
	for w := 0; w < 8; w++ {
		go func(w int) {
			defer func() { done <- struct{}{} }()
			key := fmt.Sprintf("backups/e2e/fleet%d/%d.db", w, w)
			for i := 0; i < 20; i++ {
				req, err := http.NewRequest(http.MethodPut, ts.URL+"/"+key, strings.NewReader(fmt.Sprintf("w%d-i%d", w, i)))
				if err != nil {
					t.Error(err)
					return
				}
				if resp, err := client.Do(req); err != nil {
					t.Error(err)
					return
				} else {
					resp.Body.Close()
				}
				resp, err := client.Get(ts.URL + "/" + key)
				if err != nil {
					t.Error(err)
					return
				}
				_, _ = io.Copy(io.Discard, resp.Body)
				resp.Body.Close()
			}
		}(w)
	}
	for w := 0; w < 8; w++ {
		<-done
	}
}
