package processing

import (
	"bytes"
	"context"
	"encoding/json"
	"image"
	"image/color"
	"image/jpeg"
	"image/png"
	"io"
	"net/http"
	"strings"
	"testing"
)

func TestHouseholdAmountsRequireSupportedCurrency(t *testing.T) {
	const id = "10000000-0000-4000-8000-000000000001"
	amount := int64(120)
	for _, code := range []string{"JPY", "CNY", "KWD", "CLF", "ZZZ"} {
		record := HouseholdRecord{ID: id, Kind: "repair", Title: "Repair", CostMinor: &amount, Currency: code}
		receipt := Receipt{ID: id, Store: "Store", PurchaseDate: "2026-11-30", Currency: code,
			TotalMinor: &amount, Lines: []ReceiptLine{{Label: "Item", NetMinor: &amount}}}
		want := code != "ZZZ"
		if record.valid() != want || receipt.valid() != want {
			t.Fatalf("record or receipt accepted %q incorrectly", code)
		}
	}
}

func TestNormalizeImageRejectsInvalidAndStripsMetadata(t *testing.T) {
	for _, raw := range [][]byte{nil, []byte("not an image"), make([]byte, MaxImageBytes+1)} {
		if _, err := NormalizeImage(raw); err == nil {
			t.Fatal("invalid image accepted")
		}
	}
	img := image.NewRGBA(image.Rect(0, 0, 8, 12))
	img.Set(1, 1, color.White)
	var input bytes.Buffer
	if err := png.Encode(&input, img); err != nil {
		t.Fatal(err)
	}
	output, err := NormalizeImage(input.Bytes())
	if err != nil {
		t.Fatal(err)
	}
	config, err := jpeg.DecodeConfig(bytes.NewReader(output))
	if err != nil || config.Width != 8 || config.Height != 12 {
		t.Fatalf("bad normalized output: %#v %v", config, err)
	}
}

func TestOrientationUsesViewWithoutFullImageCopy(t *testing.T) {
	src := image.NewNRGBA64(image.Rect(0, 0, 3, 2))
	for y := 0; y < 2; y++ {
		for x := 0; x < 3; x++ {
			src.Set(x, y, color.NRGBA64{R: uint16(100 * x), G: uint16(100 * y), A: 65535})
		}
	}
	view := orientImage(src, 6)
	if _, ok := view.(orientedImage); !ok {
		t.Fatal("orientation allocated full image")
	}
	if view.Bounds().Dx() != 2 || view.Bounds().Dy() != 3 {
		t.Fatal("orientation bounds")
	}
	for y := 0; y < 3; y++ {
		for x := 0; x < 2; x++ {
			if view.At(x, y) != src.At(y, 1-x) {
				t.Fatal("orientation pixel mismatch")
			}
		}
	}
}

func TestAIUnknownProviderOutcomeDoesNotAutomaticallyFailOver(t *testing.T) {
	for _, image := range [][]byte{nil, {1, 2, 3}} {
		calls := 0
		c := AIConfig{
			Endpoints: []AIEndpoint{
				{Endpoint: "http://one.test/v1", Model: "model", Protocol: "chat"},
				{Endpoint: "http://two.test/v1", Model: "model", Protocol: "chat"},
			},
			Client: &http.Client{Transport: roundTripFunc(func(*http.Request) (*http.Response, error) {
				calls++
				return nil, context.DeadlineExceeded
			})},
		}
		if _, err := c.call(context.Background(), AIRequest{User: "text", Image: image}, nil); err != ErrOutcomeUnknown || calls != 1 {
			t.Fatalf("automatic duplicate inference: calls=%d err=%v", calls, err)
		}
	}
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestAIImagePayload(t *testing.T) {
	const imageURL = "data:image/jpeg;base64,AQID"
	type inputMessage struct {
		Role    string          `json:"role"`
		Content json.RawMessage `json:"content"`
	}
	for _, protocol := range []string{"chat", "responses"} {
		t.Run(protocol, func(t *testing.T) {
			client := &http.Client{Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
				var body struct {
					Messages []inputMessage `json:"messages"`
					Input    []inputMessage `json:"input"`
					Store    *bool          `json:"store"`
				}
				if err := json.NewDecoder(req.Body).Decode(&body); err != nil {
					t.Fatal(err)
				}
				messages := body.Messages
				wantParts := `[{"text":"What is in the photo?","type":"text"},{"image_url":{"url":"` + imageURL + `"},"type":"image_url"}]`
				wantPath := "/v1/chat/completions"
				if protocol == "responses" {
					messages = body.Input
					wantParts = `[{"text":"What is in the photo?","type":"input_text"},{"image_url":"` + imageURL + `","type":"input_image"}]`
					wantPath = "/v1/responses"
					if body.Store == nil || *body.Store {
						t.Fatal("Responses must disable storage")
					}
				}
				if req.URL.Path != wantPath || len(messages) != 3 ||
					messages[2].Role != "user" || string(messages[2].Content) != wantParts ||
					string(messages[1].Content) != `"Earlier answer"` {
					t.Fatalf("unexpected request path or messages: %s %#v", req.URL.Path, messages)
				}
				return &http.Response{StatusCode: http.StatusOK, Body: io.NopCloser(strings.NewReader(`{"output_text":"A box."}`))}, nil
			})}
			config := AIConfig{Client: client, Endpoints: []AIEndpoint{{Endpoint: "http://operator.local/v1", Model: "vision", Protocol: protocol}}}
			out, err := config.call(context.Background(), AIRequest{
				User: "What is in the photo?", Image: []byte{1, 2, 3},
				History: []Message{{Role: "assistant", Content: "Earlier answer"}},
			}, nil)
			if err != nil || out.Content != "A box." {
				t.Fatalf("unexpected result: %#v %v", out, err)
			}
		})
	}
}

func TestAIBadImageRejectedBeforeDatabaseOrInference(t *testing.T) {
	config := AIConfig{Endpoints: []AIEndpoint{{Endpoint: "http://operator.local/v1", Model: "vision", Protocol: "chat"}}}
	service := New(nil, config)
	for _, image := range [][]byte{{}, []byte("not an image"), make([]byte, MaxImageBytes+1)} {
		_, err := service.Analyze(context.Background(), "", "", AIRequest{
			ID: "10000000-0000-4000-8000-000000000001", User: "Describe this", Image: image,
		}, nil)
		if err != ErrAIImageInvalid {
			t.Fatalf("expected invalid image, got %v", err)
		}
	}
}

func TestAIUsesOnlyOperatorDestinationAndExtractsText(t *testing.T) {
	for _, protocol := range []string{"chat", "responses"} {
		t.Run(protocol, func(t *testing.T) {
			calls := 0
			client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
				calls++
				if r.URL.Host != "operator.local" || r.Header.Get("Authorization") != "Bearer server-secret" {
					t.Fatal("destination/key changed")
				}
				var body map[string]any
				if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
					t.Fatal(err)
				}
				if body["tools"] != nil || body["model"] != "server-model" {
					t.Fatal("model/tools not constrained")
				}
				response := `{"choices":[{"message":{"content":[{"type":"text","text":"draft"}]}}],"usage":{"total_tokens":3}}`
				if protocol == "responses" {
					response = `{"output":[{"type":"reasoning","content":[{"type":"output_text","text":"secret reasoning"}]},{"type":"message","content":[{"type":"output_text","text":"draft"}]}]}`
				}
				return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(response))}, nil
			})}
			c := AIConfig{Client: client, Endpoints: []AIEndpoint{{Endpoint: "http://operator.local/v1", Key: "server-secret", Model: "server-model", Protocol: protocol, Level: "primary"}}}
			result, err := c.call(context.Background(), AIRequest{System: "contract", User: "untrusted OCR"}, nil)
			if err != nil || result.Content != "draft" || result.Model != "server-model" || result.Protocol != protocol || calls != 1 {
				t.Fatalf("bad AI response: %#v %v calls=%d", result, err, calls)
			}
		})
	}
}
func TestAIEnvRejectsCredentialsQueriesAndUnknownProtocol(t *testing.T) {
	for _, endpoint := range []string{"https://user:pass@example.test/v1", "https://example.test/v1?api_key=secret", "file:///etc/passwd"} {
		t.Setenv("AI_ENDPOINT", endpoint)
		t.Setenv("AI_MODEL", "model")
		if len(AIFromEnv().Endpoints) != 0 {
			t.Fatal("invalid provider enabled")
		}
	}
}

func TestCameraEXIFOrientationIsAppliedBeforeMetadataRemoval(t *testing.T) {
	img := image.NewRGBA(image.Rect(0, 0, 8, 12))
	var encoded bytes.Buffer
	if err := jpeg.Encode(&encoded, img, nil); err != nil {
		t.Fatal(err)
	}
	// One little-endian TIFF orientation tag (rotate 90 degrees clockwise).
	exif := []byte{'E', 'x', 'i', 'f', 0, 0, 'I', 'I', 42, 0, 8, 0, 0, 0, 1, 0, 0x12, 1, 3, 0, 1, 0, 0, 0, 6, 0, 0, 0, 0, 0, 0, 0}
	raw := append([]byte{0xff, 0xd8, 0xff, 0xe1, 0, byte(len(exif) + 2)}, exif...)
	raw = append(raw, encoded.Bytes()[2:]...)
	if jpegOrientation(raw) != 6 {
		t.Fatal("orientation tag not parsed")
	}
	output, err := NormalizeImage(raw)
	if err != nil {
		t.Fatal(err)
	}
	config, err := jpeg.DecodeConfig(bytes.NewReader(output))
	if err != nil || config.Width != 12 || config.Height != 8 {
		t.Fatalf("camera orientation lost: %#v %v", config, err)
	}
	if bytes.Contains(output, []byte("Exif")) {
		t.Fatal("EXIF retained")
	}
}
