package processing

import (
	"bufio"
	"encoding/json"
	"io"
	"strings"
)

func readAIStream(body io.Reader, protocol string, onDelta func(string) error) (string, json.RawMessage, error) {
	const maxTextBytes = 1 << 20
	scanner := bufio.NewScanner(io.LimitReader(body, 4<<20))
	scanner.Buffer(make([]byte, 4096), maxTextBytes)
	var data, text strings.Builder
	usage := json.RawMessage(`{}`)
	for scanner.Scan() {
		line := scanner.Text()
		if strings.HasPrefix(line, "data:") {
			if data.Len()+len(line) > maxTextBytes {
				return "", nil, ErrOutcomeUnknown
			}
			data.WriteString(strings.TrimPrefix(line[5:], " "))
			data.WriteByte('\n')
			continue
		}
		if line != "" || data.Len() == 0 {
			continue
		}
		payload := strings.TrimSpace(data.String())
		data.Reset()
		if protocol == "chat" && payload == "[DONE]" {
			if strings.TrimSpace(text.String()) == "" {
				return "", nil, ErrOutcomeUnknown
			}
			return text.String(), usage, nil
		}
		var event struct {
			Type     string                     `json:"type"`
			Delta    json.RawMessage            `json:"delta"`
			Usage    json.RawMessage            `json:"usage"`
			Error    json.RawMessage            `json:"error"`
			Response map[string]json.RawMessage `json:"response"`
			Choices  []struct {
				Index  int    `json:"index"`
				Finish string `json:"finish_reason"`
				Delta  struct {
					Content string `json:"content"`
				} `json:"delta"`
			} `json:"choices"`
		}
		if json.Unmarshal([]byte(payload), &event) != nil || (event.Error != nil && string(event.Error) != "null") {
			return "", nil, ErrOutcomeUnknown
		}
		var delta string
		if protocol == "responses" {
			switch event.Type {
			case "response.output_text.delta":
				if json.Unmarshal(event.Delta, &delta) != nil {
					return "", nil, ErrOutcomeUnknown
				}
			case "response.completed":
				content := responseText(event.Response)
				if content == "" {
					content = text.String()
				}
				if strings.TrimSpace(content) == "" || event.Response == nil {
					return "", nil, ErrOutcomeUnknown
				}
				if value := event.Response["usage"]; value != nil {
					usage = value
				}
				return content, usage, nil
			case "response.failed", "response.incomplete", "error":
				return "", nil, ErrOutcomeUnknown
			}
		} else {
			if event.Usage != nil && string(event.Usage) != "null" {
				usage = event.Usage
			}
			for _, choice := range event.Choices {
				if choice.Index == 0 {
					if choice.Finish != "" && choice.Finish != "stop" {
						return "", nil, ErrOutcomeUnknown
					}
					delta = choice.Delta.Content
					break
				}
			}
		}
		if delta != "" {
			if text.Len()+len(delta) > maxTextBytes || onDelta(delta) != nil {
				return "", nil, ErrOutcomeUnknown
			}
			text.WriteString(delta)
		}
	}
	// A disconnected stream cannot certify that the provider completed.
	return "", nil, ErrOutcomeUnknown
}
