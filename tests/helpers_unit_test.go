package test

import (
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestUnitExtractSchematicStringOutput(t *testing.T) {
	outputs := map[string]interface{}{
		"wrapped_string": map[string]interface{}{
			"value":     "guid-1234",
			"type":      "string",
			"sensitive": false,
		},
		"plain_string": "tenant-5678",
		"nil_value":    nil,
		"wrapped_nil": map[string]interface{}{
			"value": nil,
			"type":  "string",
		},
		"non_string": 42,
		"wrapped_non_string": map[string]interface{}{
			"value": 42,
			"type":  "number",
		},
	}

	assert.Equal(t, "guid-1234", extractSchematicStringOutput(outputs, "wrapped_string"))
	assert.Equal(t, "tenant-5678", extractSchematicStringOutput(outputs, "plain_string"))
	assert.Equal(t, "", extractSchematicStringOutput(outputs, "missing_key"))
	assert.Equal(t, "", extractSchematicStringOutput(outputs, "nil_value"))
	assert.Equal(t, "", extractSchematicStringOutput(outputs, "wrapped_nil"))
	assert.Equal(t, "", extractSchematicStringOutput(outputs, "non_string"))
	assert.Equal(t, "", extractSchematicStringOutput(outputs, "wrapped_non_string"))
	assert.Equal(t, "", extractSchematicStringOutput(nil, "wrapped_string"))
}

func TestUnitExtractSchematicMapOutput(t *testing.T) {
	outputs := map[string]interface{}{
		"wrapped_map": map[string]interface{}{
			"value": map[string]interface{}{
				"pg-a": "id-1",
				"pg-b": "id-2",
				"bad":  123,
			},
			"type": "map",
		},
		"plain_map": map[string]string{
			"k1": "v1",
		},
		"empty_wrapped": map[string]interface{}{
			"value": map[string]interface{}{},
		},
		"nil_val": nil,
	}

	assert.Equal(t, map[string]string{"pg-a": "id-1", "pg-b": "id-2"}, extractSchematicMapOutput(outputs, "wrapped_map"))
	assert.Equal(t, map[string]string{"k1": "v1"}, extractSchematicMapOutput(outputs, "plain_map"))
	assert.Equal(t, map[string]string{}, extractSchematicMapOutput(outputs, "empty_wrapped"))
	assert.Equal(t, map[string]string{}, extractSchematicMapOutput(outputs, "missing"))
	assert.Equal(t, map[string]string{}, extractSchematicMapOutput(outputs, "nil_val"))
	assert.Equal(t, map[string]string{}, extractSchematicMapOutput(nil, "wrapped_map"))
}

func TestUnitBRSAPIGetWithRetry(t *testing.T) {
	t.Run("retries 503 and 429 then succeeds", func(t *testing.T) {
		var attempts atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			assert.Equal(t, "Bearer test-token", r.Header.Get("Authorization"))
			assert.Equal(t, "tenant/", r.Header.Get("X-IBM-Tenant-Id"))
			assert.Equal(t, "application/json", r.Header.Get("Accept"))
			switch attempts.Add(1) {
			case 1:
				w.WriteHeader(http.StatusServiceUnavailable)
				_, _ = w.Write([]byte("service unavailable"))
			case 2:
				w.WriteHeader(http.StatusTooManyRequests)
				_, _ = w.Write([]byte("rate limited"))
			default:
				w.WriteHeader(http.StatusOK)
				_, _ = w.Write([]byte(`{"ok":true}`))
			}
		}))
		defer srv.Close()

		body, err := brsAPIGetWithClient(srv.Client(), srv.URL+"/v2/data-protect/policies", "test-token", "tenant/", 4, time.Millisecond)
		require.NoError(t, err)
		assert.JSONEq(t, `{"ok":true}`, string(body))
		assert.Equal(t, int32(3), attempts.Load())
	})

	t.Run("does not retry non-retryable 404", func(t *testing.T) {
		var attempts atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			attempts.Add(1)
			w.WriteHeader(http.StatusNotFound)
			_, _ = w.Write([]byte("not found"))
		}))
		defer srv.Close()

		_, err := brsAPIGetWithClient(srv.Client(), srv.URL+"/v2/data-protect/policies", "test-token", "tenant/", 4, time.Millisecond)
		require.Error(t, err)
		assert.Contains(t, err.Error(), "HTTP 404")
		assert.Equal(t, int32(1), attempts.Load())
	})

	t.Run("exhausts retries on persistent 502", func(t *testing.T) {
		var attempts atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			attempts.Add(1)
			w.WriteHeader(http.StatusBadGateway)
			_, _ = w.Write([]byte("bad gateway"))
		}))
		defer srv.Close()

		_, err := brsAPIGetWithClient(srv.Client(), srv.URL+"/v2/data-protect/policies", "test-token", "tenant/", 3, time.Millisecond)
		require.Error(t, err)
		assert.Contains(t, err.Error(), "HTTP 502")
		assert.Contains(t, err.Error(), "3 attempts")
		assert.Equal(t, int32(3), attempts.Load())
	})
}

func TestUnitValidateAdvancedPoliciesResponse(t *testing.T) {
	const advName = "ocp-pol-abc-adv-policy"
	const guid = "e0c89382-56e2-453f-906e-a2b91a60f19a"

	validWithUTC := `{
		"policies": [
			{
				"name": "Basic",
				"backupPolicy": {
					"regular": {
						"incremental": {"schedule": {"unit": "Days", "daySchedule": {"frequency": 1}}},
						"retention": {"unit": "Days", "duration": 30}
					}
				}
			},
			{
				"name": "ocp-pol-abc-adv-policy",
				"backupPolicy": {
					"regular": {
						"incremental": {
							"schedule": {
								"unit": "Weeks",
								"weekSchedule": {"dayOfWeek": ["Monday", "Thursday"]}
							}
						},
						"retention": {
							"unit": "Days",
							"duration": 2,
							"dataLockConfig": {
								"mode": "Administrative",
								"unit": "Days",
								"duration": 1
							}
						}
					}
				},
				"blackoutWindow": [
					{
						"day": "Sunday",
						"startTime": {"hour": 2, "minute": 0, "timeZone": "UTC"},
						"endTime": {"hour": 4, "minute": 0, "timeZone": "UTC"}
					}
				]
			}
		]
	}`

	validWithoutTZ := `{
		"policies": [
			{"name": "Basic"},
			{
				"name": "ocp-pol-abc-adv-policy",
				"backupPolicy": {
					"regular": {
						"incremental": {"schedule": {"unit": "Weeks", "weekSchedule": {"dayOfWeek": ["Thursday", "Monday"]}}},
						"retention": {"unit": "Days", "duration": 2, "dataLockConfig": {"mode": "Administrative", "unit": "Days", "duration": 1}}
					}
				},
				"blackoutWindow": [
					{"day": "Sunday", "startTime": {"hour": 2, "minute": 0}, "endTime": {"hour": 4, "minute": 0}}
				]
			}
		]
	}`

	require.NoError(t, validateAdvancedPoliciesResponse([]byte(validWithUTC), advName, guid))
	require.NoError(t, validateAdvancedPoliciesResponse([]byte(validWithoutTZ), advName, guid))

	t.Run("missing advanced policy", func(t *testing.T) {
		err := validateAdvancedPoliciesResponse([]byte(`{"policies":[{"name":"Basic"}]}`), advName, guid)
		require.Error(t, err)
		assert.Contains(t, err.Error(), advName)
	})

	t.Run("missing Basic policy", func(t *testing.T) {
		body := `{
			"policies": [{
				"name": "ocp-pol-abc-adv-policy",
				"backupPolicy": {
					"regular": {
						"incremental": {"schedule": {"unit": "Weeks", "weekSchedule": {"dayOfWeek": ["Monday", "Thursday"]}}},
						"retention": {"unit": "Days", "duration": 2, "dataLockConfig": {"mode": "Administrative", "unit": "Days", "duration": 1}}
					}
				},
				"blackoutWindow": [{"day": "Sunday", "startTime": {"hour": 2, "minute": 0}, "endTime": {"hour": 4, "minute": 0}}]
			}]
		}`
		err := validateAdvancedPoliciesResponse([]byte(body), advName, guid)
		require.Error(t, err)
		assert.Contains(t, err.Error(), "Basic")
	})

	t.Run("wrong dayOfWeek", func(t *testing.T) {
		body := `{
			"policies": [
				{"name": "Basic"},
				{
					"name": "ocp-pol-abc-adv-policy",
					"backupPolicy": {
						"regular": {
							"incremental": {"schedule": {"unit": "Weeks", "weekSchedule": {"dayOfWeek": ["Monday", "Friday"]}}},
							"retention": {"unit": "Days", "duration": 2, "dataLockConfig": {"mode": "Administrative", "unit": "Days", "duration": 1}}
						}
					},
					"blackoutWindow": [{"day": "Sunday", "startTime": {"hour": 2, "minute": 0}, "endTime": {"hour": 4, "minute": 0}}]
				}
			]
		}`
		err := validateAdvancedPoliciesResponse([]byte(body), advName, guid)
		require.Error(t, err)
		assert.Contains(t, err.Error(), "Monday+Thursday")
	})

	t.Run("missing dataLockConfig", func(t *testing.T) {
		body := `{
			"policies": [
				{"name": "Basic"},
				{
					"name": "ocp-pol-abc-adv-policy",
					"backupPolicy": {
						"regular": {
							"incremental": {"schedule": {"unit": "Weeks", "weekSchedule": {"dayOfWeek": ["Monday", "Thursday"]}}},
							"retention": {"unit": "Days", "duration": 2}
						}
					},
					"blackoutWindow": [{"day": "Sunday", "startTime": {"hour": 2, "minute": 0}, "endTime": {"hour": 4, "minute": 0}}]
				}
			]
		}`
		err := validateAdvancedPoliciesResponse([]byte(body), advName, guid)
		require.Error(t, err)
		assert.Contains(t, err.Error(), "dataLockConfig")
	})

	t.Run("wrong blackoutWindow", func(t *testing.T) {
		body := `{
			"policies": [
				{"name": "Basic"},
				{
					"name": "ocp-pol-abc-adv-policy",
					"backupPolicy": {
						"regular": {
							"incremental": {"schedule": {"unit": "Weeks", "weekSchedule": {"dayOfWeek": ["Monday", "Thursday"]}}},
							"retention": {"unit": "Days", "duration": 2, "dataLockConfig": {"mode": "Administrative", "unit": "Days", "duration": 1}}
						}
					},
					"blackoutWindow": [{"day": "Saturday", "startTime": {"hour": 2, "minute": 0}, "endTime": {"hour": 4, "minute": 0}}]
				}
			]
		}`
		err := validateAdvancedPoliciesResponse([]byte(body), advName, guid)
		require.Error(t, err)
		assert.Contains(t, err.Error(), "blackoutWindow")
	})

	t.Run("non-UTC blackoutWindow timeZone", func(t *testing.T) {
		body := `{
			"policies": [
				{"name": "Basic"},
				{
					"name": "ocp-pol-abc-adv-policy",
					"backupPolicy": {
						"regular": {
							"incremental": {"schedule": {"unit": "Weeks", "weekSchedule": {"dayOfWeek": ["Monday", "Thursday"]}}},
							"retention": {"unit": "Days", "duration": 2, "dataLockConfig": {"mode": "Administrative", "unit": "Days", "duration": 1}}
						}
					},
					"blackoutWindow": [{"day": "Sunday", "startTime": {"hour": 2, "minute": 0, "timeZone": "America/New_York"}, "endTime": {"hour": 4, "minute": 0, "timeZone": "America/New_York"}}]
				}
			]
		}`
		err := validateAdvancedPoliciesResponse([]byte(body), advName, guid)
		require.Error(t, err)
		assert.Contains(t, err.Error(), "blackoutWindow")
	})
}
