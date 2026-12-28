package geodata

import (
	"io"
	"net/http"
	"testing"
)

type oversizedInterruptedBody struct{}

func (oversizedInterruptedBody) Read(p []byte) (int, error) {
	return copy(p, sample+"!"), io.ErrUnexpectedEOF
}

func TestOversizedInterruptedDownloadDoesNotRetry(t *testing.T) {
	s := storeFor(t)
	s.client.Transport = transport(func(*http.Request) (*http.Response, error) {
		return &http.Response{
			StatusCode:    http.StatusOK,
			ContentLength: -1,
			Body:          io.NopCloser(oversizedInterruptedBody{}),
		}, nil
	})
	retry, err := s.updateWithRetryHint(t.Context(), sampleSource())
	if retry || err != ErrIntegrity {
		t.Fatalf("retry=%v, error=%v", retry, err)
	}
}
