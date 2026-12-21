package main

// mqtt.go — retained MQTT contract + HA discovery publication.

import (
	"encoding/json"
	"fmt"
	"time"

	mqtt "github.com/eclipse/paho.mqtt.golang"
)

type mqttPublisher struct{ c mqtt.Client }

func newMQTTPublisher(url string) (*mqttPublisher, error) {
	opts := mqtt.NewClientOptions().
		AddBroker(url).
		SetClientID("roster-writer").
		SetAutoReconnect(true).
		SetConnectRetry(true).
		SetConnectRetryInterval(10 * time.Second).
		SetKeepAlive(30 * time.Second)
	c := mqtt.NewClient(opts)
	tok := c.Connect()
	if !tok.WaitTimeout(15 * time.Second) {
		return nil, fmt.Errorf("connect timeout")
	}
	if err := tok.Error(); err != nil {
		return nil, err
	}
	return &mqttPublisher{c: c}, nil
}

func (p *mqttPublisher) close() { p.c.Disconnect(250) }

func (p *mqttPublisher) pub(topic, payload string) error {
	tok := p.c.Publish(topic, 1, true, payload)
	if !tok.WaitTimeout(10 * time.Second) {
		return fmt.Errorf("publish %s: timeout", topic)
	}
	return tok.Error()
}

// publishContract publishes the state, the JSON attributes, derived roster
// sensors, and HA discovery configs — all retained. Uses `default_entity_id`
// (HA 2025.10+ replacement for deprecated `object_id`) so HA assigns the
// exact canonical entity IDs.
func (p *mqttPublisher) publishContract(cfg config, c Contract, ch ChangeLogSummary, now time.Time) error {
	device := map[string]any{
		"identifiers":  []string{"jupiter_platform"},
		"name":         "Jupiter Platform",
		"manufacturer": "Jupiter Quarters",
	}
	updatedUTC := now.UTC().Format("2006-01-02 15:04:05")

	attrs := map[string]any{
		"shift_date":           c.ShiftDate,
		"day":                  c.Day,
		"start_local":          c.StartLocal,
		"end_local":            c.EndLocal,
		"location":             c.Location,
		"duration_hours":       c.DurationHours,
		"starts_in_hours":      c.StartsInHours,
		"end_iso":              c.EndISO,
		"this_week_count":      c.ThisWeekCount,
		"this_week_hours":      c.ThisWeekHours,
		"upcoming":             c.Upcoming,
		"wake_time_iso":        c.WakeTimeISO,
		"today_mode":           c.TodayMode,
		"early_start_tomorrow": c.EarlyStartTomorrow,
		"writer_updated_utc":   updatedUTC,
		"writer":               "roster-writer",
	}
	ab, err := json.Marshal(attrs)
	if err != nil {
		return err
	}
	disc := map[string]any{
		"name":                  "Next Shift",
		"unique_id":             "jupiter_" + cfg.objectID,
		"default_entity_id":     "sensor." + cfg.objectID,
		"state_topic":           cfg.topicBase + "/state",
		"json_attributes_topic": cfg.topicBase + "/attributes",
		"device_class":          "timestamp",
		"icon":                  "mdi:calendar-clock",
		"device":                device,
	}
	db, err := json.Marshal(disc)
	if err != nil {
		return err
	}

	if err := p.pub(cfg.topicBase+"/state", c.State); err != nil {
		return err
	}
	if err := p.pub(cfg.topicBase+"/attributes", string(ab)); err != nil {
		return err
	}
	if err := p.pub(cfg.discoveryPre+"/sensor/jupiter_"+cfg.objectID+"/config", string(db)); err != nil {
		return err
	}

	// Derived wake time (next shift start - 60m) for native HA trigger: time.
	if err := p.pub(cfg.topicBase+"/wake_time", c.WakeTimeISO); err != nil {
		return err
	}
	wakeDisc, err := json.Marshal(map[string]any{
		"name":              "Next Shift Wake Time",
		"unique_id":         "jupiter_next_shift_wake_time",
		"default_entity_id": "sensor.next_shift_wake_time",
		"state_topic":       cfg.topicBase + "/wake_time",
		"device_class":      "timestamp",
		"icon":              "mdi:alarm",
		"device":            device,
	})
	if err != nil {
		return err
	}
	if err := p.pub(cfg.discoveryPre+"/sensor/jupiter_next_shift_wake_time/config", string(wakeDisc)); err != nil {
		return err
	}

	// Today's Brisbane roster classification (shift / paid_leave / unpaid_leave / other / off).
	if err := p.pub(cfg.topicBase+"/today_mode", c.TodayMode); err != nil {
		return err
	}
	todayDisc, err := json.Marshal(map[string]any{
		"name":              "Roster Today Mode",
		"unique_id":         "jupiter_roster_today_mode",
		"default_entity_id": "sensor.roster_today_mode",
		"state_topic":       cfg.topicBase + "/today_mode",
		"icon":              "mdi:calendar-today",
		"device":            device,
	})
	if err != nil {
		return err
	}
	if err := p.pub(cfg.discoveryPre+"/sensor/jupiter_roster_today_mode/config", string(todayDisc)); err != nil {
		return err
	}

	// Tomorrow early-start flag (shift starting before 06:00 Brisbane local).
	earlyPayload := "OFF"
	if c.EarlyStartTomorrow {
		earlyPayload = "ON"
	}
	if err := p.pub(cfg.topicBase+"/early_start_tomorrow", earlyPayload); err != nil {
		return err
	}
	earlyDisc, err := json.Marshal(map[string]any{
		"name":              "Roster Early Start Tomorrow",
		"unique_id":         "jupiter_roster_early_start_tomorrow",
		"default_entity_id": "binary_sensor.roster_early_start_tomorrow",
		"state_topic":       cfg.topicBase + "/early_start_tomorrow",
		"payload_on":        "ON",
		"payload_off":       "OFF",
		"icon":              "mdi:weather-sunset-up",
		"device":            device,
	})
	if err != nil {
		return err
	}
	if err := p.pub(cfg.discoveryPre+"/binary_sensor/jupiter_roster_early_start_tomorrow/config", string(earlyDisc)); err != nil {
		return err
	}

	// Recent shift_change_log summary (count over last 7 days + latest 10 rows).
	recent := ch.Recent
	if recent == nil {
		recent = []ChangeLogEntry{}
	}
	chAttrs, err := json.Marshal(map[string]any{
		"recent":             recent,
		"writer_updated_utc": updatedUTC,
		"writer":             "roster-writer",
	})
	if err != nil {
		return err
	}
	if err := p.pub(cfg.topicBase+"/change_log/state", fmt.Sprintf("%d", ch.CountLast7d)); err != nil {
		return err
	}
	if err := p.pub(cfg.topicBase+"/change_log/attributes", string(chAttrs)); err != nil {
		return err
	}
	chDisc, err := json.Marshal(map[string]any{
		"name":                  "Shift Change Log",
		"unique_id":             "jupiter_shift_change_log",
		"default_entity_id":     "sensor.shift_change_log",
		"state_topic":           cfg.topicBase + "/change_log/state",
		"json_attributes_topic": cfg.topicBase + "/change_log/attributes",
		"icon":                  "mdi:history",
		"device":                device,
	})
	if err != nil {
		return err
	}
	if err := p.pub(cfg.discoveryPre+"/sensor/jupiter_shift_change_log/config", string(chDisc)); err != nil {
		return err
	}

	// Retire the dual-run discovery topic once flipped to canonical next_shift.
	if cfg.objectID == "next_shift" {
		if err := p.pub(cfg.discoveryPre+"/sensor/jupiter_next_shift_roster/config", ""); err != nil {
			return err
		}
	}
	return nil
}
