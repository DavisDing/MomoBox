package processing

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"
)

func TestAIStreamsBeforeCompletion(t *testing.T) {
	for _, tc := range []struct{ protocol, delta, completion string }{
		{"chat", "{\"choices\":[{\"delta\":{\"content\":\"第一段\"}}]}",
			"{\"choices\":[],\"usage\":{\"total_tokens\":12}}\n\ndata: [DONE]"},
		{"responses", "{\"type\":\"response.output_text.delta\",\"delta\":\"第一段\"}",
			"{\"type\":\"response.completed\",\"response\":{\"output_text\":\"第一段\",\"usage\":{\"total_tokens\":12}}}"},
	} {
		t.Run(tc.protocol, func(t *testing.T) {
			reader, writer := io.Pipe()
			defer reader.Close()
			defer writer.Close()
			delivered := make(chan struct{}, 1)
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			go func() {
				defer writer.Close()
				_, _ = io.WriteString(writer, "data: "+tc.delta+"\n\n")
				// The terminal event is held until the consumer actually
				// receives the first fragment.
				select {
				case <-delivered:
					_, _ = io.WriteString(writer, "data: "+tc.completion+"\n\n")
				case <-ctx.Done():
				}
			}()
			defer func() {
				select {
				case delivered <- struct{}{}:
				default:
				}
			}()
			c := AIConfig{
				Endpoints: []AIEndpoint{{Endpoint: "http://model.local/v1", Model: "vision", Protocol: tc.protocol}},
				Client: &http.Client{Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
					var body map[string]any
					if err := json.NewDecoder(req.Body).Decode(&body); err != nil || body["stream"] != true {
						t.Fatalf("stream request missing: %v", err)
					}
					return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"text/event-stream; charset=utf-8"}}, Body: reader}, nil
				})},
			}
			var preview string
			result, err := c.call(ctx, AIRequest{User: "这是什么？", Image: []byte{1, 2}}, func(delta string) error {
				preview += delta
				delivered <- struct{}{}
				return nil
			})
			if err != nil || preview != "第一段" || result.Content != preview || string(result.Usage) != "{\"total_tokens\":12}" {
				t.Fatalf("unexpected stream result: %#v %q %v", result, preview, err)
			}
		})
	}
}

func TestAIStreamDoesNotRetryOrReturnIncompleteTextAsSuccess(t *testing.T) {
	for _, tail := range []string{"", "data: invalid\n\n", "data: {\"error\":{\"message\":\"failed\"}}\n\n"} {
		calls := 0
		endpoint := AIEndpoint{Endpoint: "http://model.local/v1", Model: "text", Protocol: "chat"}
		c := AIConfig{
			Endpoints: []AIEndpoint{endpoint, endpoint},
			Client: &http.Client{Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
				calls++
				return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"text/event-stream"}},
					Body: io.NopCloser(strings.NewReader("data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n\n" + tail))}, nil
			})},
		}
		out, err := c.call(context.Background(), AIRequest{User: "hello"}, func(string) error { return nil })
		if err != ErrOutcomeUnknown || calls != 1 || out.Content != "" {
			t.Fatalf("unexpected incomplete outcome: %v, %d calls, %#v", err, calls, out)
		}
	}
}
