package hahttp

import (
	"context"
	"github.com/momobox/backend/internal/homeassistant"
	"net/http"
)

var _ homeassistant.FusionClient = (*Client)(nil)

func (c *Client) ReadFusion(ctx context.Context, base, token string, plan bool) (*homeassistant.FusionSnapshot, error) {
	var snapshot homeassistant.FusionSnapshot
	path := []string{"api", "homekit_fusion", "shared"}
	if plan {
		path = append(path, "plan")
	}
	status, err := c.request(ctx, http.MethodGet, base, token, path, nil, &snapshot)
	if err != nil {
		return nil, err
	}
	if status == http.StatusNotFound {
		return nil, nil
	}
	if status != http.StatusOK {
		return nil, statusError(status)
	}
	return &snapshot, nil
}

func (c *Client) EditFusion(ctx context.Context, base, token string, req homeassistant.FusionEdit) error {
	var result struct {
		Saved bool `json:"saved"`
	}
	status, err := c.request(ctx, http.MethodPost, base, token, []string{"api", "homekit_fusion", "shared"}, req, &result)
	if status == http.StatusConflict {
		return &homeassistant.BusinessError{Code: homeassistant.CodeInvalidArgument, Message: "Fusion rejected mapping or revision"}
	}
	if err != nil || status != http.StatusOK || !result.Saved {
		return &homeassistant.BusinessError{Code: homeassistant.CodeIntegrationUnavailable, Message: "refresh Fusion before retrying"}
	}
	return nil
}
