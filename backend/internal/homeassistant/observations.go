package homeassistant

import "time"

type ObservationRule struct {
	IntegrationID string `json:"integration_id"`
	EntityID      string `json:"entity_id"`
	Kind          string `json:"kind"`
	StartState    string `json:"start_state"`
	EndState      string `json:"end_state"`
	CycleLimit    int    `json:"cycle_limit"`
	DayLimit      int    `json:"day_limit"`
}

type MaintenanceRequest struct {
	IntegrationID string `json:"integration_id"`
	EntityID      string `json:"entity_id"`
}

type ObservationGroup struct {
	IntegrationID string    `json:"integration_id"`
	EntityID      string    `json:"entity_id"`
	Name          string    `json:"name"`
	Kind          string    `json:"kind"`
	Count         int       `json:"count"`
	FirstAt       time.Time `json:"first_at"`
	LastAt        time.Time `json:"last_at"`
}

type MaintenanceStatus struct {
	ObservationRule
	Name   string    `json:"name"`
	Since  time.Time `json:"since"`
	Cycles int       `json:"cycles"`
	Due    bool      `json:"due"`
}

type ObservationReport struct {
	Date        string              `json:"date"`
	TimeZone    string              `json:"time_zone"`
	Events      []ObservationGroup  `json:"events"`
	Maintenance []MaintenanceStatus `json:"maintenance"`
}
