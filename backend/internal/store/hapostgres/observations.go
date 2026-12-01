package hapostgres

import (
	"context"

	"github.com/momobox/backend/internal/homeassistant"
)

func (r *EventRepository) RecordTransition(ctx context.Context, target homeassistant.EventTarget, change homeassistant.StateTransition, completed bool) error {
	door := target.Door && change.From == "off" && change.To == "on"
	if !door && !completed && !target.Observed {
		return nil
	}
	_, err := r.db.ExecContext(ctx, `
WITH eligible AS (
 SELECT e.id, e.family_id, o.kind, o.start_state, o.end_state, o.recorded_from
 FROM ha_entities e JOIN ha_integrations i ON i.id=e.integration_id AND i.family_id=e.family_id
 LEFT JOIN ha_observation_rules o ON o.family_id=e.family_id AND o.entity_id=e.id
 WHERE e.family_id=$1 AND e.integration_id=$2 AND e.entity_id=$3
 AND e.deleted_at IS NULL AND i.deleted_at IS NULL AND i.enabled
)
INSERT INTO ha_observations(family_id,entity_id,kind,occurred_at)
SELECT e.family_id,e.id,k.kind,$4 FROM eligible e
CROSS JOIN LATERAL (
 SELECT 'door' AS kind WHERE $5::boolean
 UNION
 SELECT 'cycle' WHERE ($6::boolean AND e.kind IS DISTINCT FROM 'cycle') OR
   (e.kind='cycle' AND $7=e.start_state AND $8=e.end_state AND $4>=e.recorded_from AND $9>=e.recorded_from)
 UNION
 SELECT 'activity' WHERE e.kind='activity' AND $7=e.start_state AND $8=e.end_state AND $4>=e.recorded_from
) k ON CONFLICT DO NOTHING`, target.FamilyID, target.IntegrationID, target.EntityID,
		change.ChangedAt, door, completed, change.From, change.To, change.ChangedFrom)
	return err
}

const visibleObservationEntities = `
SELECT e.id,e.family_id,e.integration_id,e.entity_id,e.name,e.domain
FROM ha_entities e
JOIN ha_integrations i ON i.family_id=e.family_id AND i.id=e.integration_id AND i.enabled AND i.deleted_at IS NULL
JOIN ha_entity_permissions p ON p.family_id=e.family_id AND p.entity_id=e.id AND p.role=$2
WHERE e.family_id=$1 AND e.deleted_at IS NULL AND e.is_visible AND p.deleted_at IS NULL AND p.can_view`

func (r *EventRepository) SaveObservationRule(ctx context.Context, family, role string, v homeassistant.ObservationRule) (bool, error) {
	var statement string
	args := []any{family, role, v.IntegrationID, v.EntityID}
	if v.Kind == "disabled" {
		statement = `WITH visible AS (` + visibleObservationEntities + `)
DELETE FROM ha_observation_rules o USING visible e
WHERE o.family_id=e.family_id AND o.entity_id=e.id AND e.integration_id=$3 AND e.entity_id=$4`
	} else {
		statement = `WITH visible AS (` + visibleObservationEntities + `)
INSERT INTO ha_observation_rules AS o (family_id,entity_id,kind,start_state,end_state,cycle_limit,day_limit)
SELECT e.family_id,e.id,$5,$6,$7,$8,$9 FROM visible e
WHERE e.integration_id=$3 AND e.entity_id=$4 AND ($5<>'activity' OR e.domain='binary_sensor')
ON CONFLICT (family_id,entity_id) DO UPDATE
SET kind=EXCLUDED.kind,start_state=EXCLUDED.start_state,end_state=EXCLUDED.end_state,
cycle_limit=EXCLUDED.cycle_limit,day_limit=EXCLUDED.day_limit,
recorded_from=CASE WHEN (o.kind,o.start_state,o.end_state) IS DISTINCT FROM
 (EXCLUDED.kind,EXCLUDED.start_state,EXCLUDED.end_state) THEN CURRENT_TIMESTAMP ELSE o.recorded_from END`
		args = append(args, v.Kind, v.StartState, v.EndState, v.CycleLimit, v.DayLimit)
	}
	result, err := r.db.ExecContext(ctx, statement, args...)
	if err != nil {
		return false, err
	}
	count, err := result.RowsAffected()
	return count == 1 || v.Kind == "disabled", err
}

func (r *EventRepository) CompleteMaintenance(ctx context.Context, family, role string, v homeassistant.MaintenanceRequest, id string) (bool, error) {
	// The rule row serializes competing maintenance actions. Retry receipts
	// must not reset the counter on a later day or hide cycles after the save.
	result, err := r.db.ExecContext(ctx, `
WITH visible AS (`+visibleObservationEntities+`),
 rule AS (
  SELECT o.family_id,o.entity_id FROM ha_observation_rules o
  JOIN visible e ON e.family_id=o.family_id AND e.id=o.entity_id
  WHERE e.integration_id=$3 AND e.entity_id=$4 AND o.kind='cycle' FOR UPDATE OF o
 ), saved AS (
 INSERT INTO ha_maintenance_receipts(family_id,entity_id,id)
 SELECT family_id,entity_id,$5 FROM rule ON CONFLICT DO NOTHING RETURNING family_id,entity_id,occurred_at
 ), updated AS (
 UPDATE ha_observation_rules o SET maintained_at=greatest(o.maintained_at,s.occurred_at) FROM saved s
 WHERE o.family_id=s.family_id AND o.entity_id=s.entity_id
 )
 INSERT INTO ha_observations(family_id,entity_id,kind,occurred_at)
 SELECT family_id,entity_id,'maintenance',occurred_at FROM saved ON CONFLICT DO NOTHING`,
		family, role, v.IntegrationID, v.EntityID, id)
	if err != nil {
		return false, err
	}
	count, err := result.RowsAffected()
	if err != nil || count > 0 {
		return count > 0, err
	}
	var exists bool
	err = r.db.QueryRowContext(ctx, `WITH visible AS (`+visibleObservationEntities+`)
SELECT EXISTS (SELECT 1 FROM visible e JOIN ha_maintenance_receipts r
ON r.family_id=e.family_id AND r.entity_id=e.id
WHERE e.integration_id=$3 AND e.entity_id=$4 AND r.id=$5)`, family, role, v.IntegrationID, v.EntityID, id).Scan(&exists)
	return exists, err
}

func (r *EventRepository) ObservationReport(ctx context.Context, family, role, day string) (homeassistant.ObservationReport, error) {
	out := homeassistant.ObservationReport{Events: []homeassistant.ObservationGroup{}, Maintenance: []homeassistant.MaintenanceStatus{}}
	err := r.db.QueryRowContext(ctx, `SELECT time_zone,COALESCE(NULLIF($2,''),"date"::text)
FROM (SELECT time_zone,(now() AT TIME ZONE time_zone)::date AS "date" FROM families WHERE id=$1 AND deleted_at IS NULL) f`,
		family, day).Scan(&out.TimeZone, &out.Date)
	if err != nil {
		return out, err
	}
	rows, err := r.db.QueryContext(ctx, `WITH visible AS (`+visibleObservationEntities+`)
SELECT e.integration_id::text,e.entity_id,e.name,o.kind,count(*),min(o.occurred_at),max(o.occurred_at)
FROM visible e JOIN ha_observations o ON o.family_id=e.family_id AND o.entity_id=e.id
WHERE o.occurred_at >= ($3::date::timestamp AT TIME ZONE $4)
  AND o.occurred_at < (($3::date+1)::timestamp AT TIME ZONE $4)
GROUP BY e.integration_id,e.entity_id,e.name,o.kind
ORDER BY max(o.occurred_at) DESC,e.integration_id,e.entity_id,o.kind LIMIT 200`,
		family, role, out.Date, out.TimeZone)
	if err != nil {
		return out, err
	}
	defer rows.Close()
	for rows.Next() {
		var g homeassistant.ObservationGroup
		if err := rows.Scan(&g.IntegrationID, &g.EntityID, &g.Name, &g.Kind, &g.Count, &g.FirstAt, &g.LastAt); err != nil {
			return out, err
		}
		out.Events = append(out.Events, g)
	}
	if err := rows.Err(); err != nil {
		return out, err
	}
	rules, err := r.db.QueryContext(ctx, `WITH visible AS (`+visibleObservationEntities+`)
SELECT e.integration_id::text,e.entity_id,e.name,r.kind,r.start_state,r.end_state,r.cycle_limit,r.day_limit,
 greatest(r.recorded_from,r.maintained_at),counts.cycles,
 r.kind='cycle' AND ((r.cycle_limit>0 AND counts.cycles>=r.cycle_limit) OR
   (r.day_limit>0 AND (now() AT TIME ZONE $3)::date -
    (greatest(r.recorded_from,r.maintained_at) AT TIME ZONE $3)::date >= r.day_limit))
FROM visible e JOIN ha_observation_rules r ON r.family_id=e.family_id AND r.entity_id=e.id
CROSS JOIN LATERAL (
 SELECT count(*) AS cycles FROM ha_observations o
 WHERE r.kind='cycle' AND o.family_id=r.family_id AND o.entity_id=r.entity_id AND o.kind='cycle'
 AND o.occurred_at > greatest(r.maintained_at,r.recorded_from)
) counts
ORDER BY e.name,e.integration_id,e.entity_id`, family, role, out.TimeZone)
	if err != nil {
		return out, err
	}
	defer rules.Close()
	for rules.Next() {
		var v homeassistant.MaintenanceStatus
		if err := rules.Scan(&v.IntegrationID, &v.EntityID, &v.Name, &v.Kind, &v.StartState, &v.EndState,
			&v.CycleLimit, &v.DayLimit, &v.Since, &v.Cycles, &v.Due); err != nil {
			return out, err
		}
		out.Maintenance = append(out.Maintenance, v)
	}
	return out, rules.Err()
}
