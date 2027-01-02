package test

import (
	"net/http"
	"net/http/httptest"
	"regexp"
	"sync/atomic"
	"testing"
	"time"

	"github.com/gruntwork-io/terratest/modules/terraform"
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

func TestUnitAddTransientNetworkRetries(t *testing.T) {
	opts := &terraform.Options{
		RetryableTerraformErrors: map[string]string{
			".*Error downloading the cluster config.*i/o timeout.*": "existing ROKS OAuth entry",
		},
		MaxRetries:         1,
		TimeBetweenRetries: 5 * time.Second,
	}

	got := addTransientNetworkRetries(opts)
	assert.Same(t, opts, got)
	assert.Equal(t, 3, opts.MaxRetries)
	assert.Equal(t, 30*time.Second, opts.TimeBetweenRetries)
	assert.Contains(t, opts.RetryableTerraformErrors, ".*Error downloading the cluster config.*i/o timeout.*")
	assert.Contains(t, opts.RetryableTerraformErrors, ".*failed to download openapi.*")
	assert.Contains(t, opts.RetryableTerraformErrors, `.*Client\.Timeout or context cancellation while reading body.*`)
	assert.Contains(t, opts.RetryableTerraformErrors, `.*lookup \S+: no such host.*`)
	assert.Contains(t, opts.RetryableTerraformErrors, ".*Could not resolve host:.*")

	// Also works when RetryableTerraformErrors starts nil and preserves larger retry settings.
	nilOpts := &terraform.Options{
		MaxRetries:         5,
		TimeBetweenRetries: 45 * time.Second,
	}
	addTransientNetworkRetries(nilOpts)
	assert.Equal(t, 5, nilOpts.MaxRetries)
	assert.Equal(t, 45*time.Second, nilOpts.TimeBetweenRetries)
	assert.Len(t, nilOpts.RetryableTerraformErrors, 4)

	// Compile every regex pattern and verify realistic positive/negative matches.
	compiled := make([]*regexp.Regexp, 0, len(nilOpts.RetryableTerraformErrors))
	for pattern := range nilOpts.RetryableTerraformErrors {
		re, err := regexp.Compile(pattern)
		require.NoError(t, err, "RetryableTerraformErrors pattern must compile: %s", pattern)
		compiled = append(compiled, re)
	}
	matchesAny := func(output string) bool {
		for _, re := range compiled {
			if re.MatchString(output) {
				return true
			}
		}
		return false
	}

	positiveSamples := []string{
		"Error: installation failed\nunable to build kubernetes objects: failed to download openapi: context deadline exceeded",
		"unexpected error when reading response body. Original error: context deadline exceeded (Client.Timeout or context cancellation while reading body)",
		`Error: Delete "https://c111-e.us-east.containers.cloud.ibm.com:31152/api/v1/secrets/brsagent-token": dial tcp: lookup c111-e.us-east.containers.cloud.ibm.com: no such host`,
		"fatal: unable to access 'https://github.com/terraform-ibm-modules/terraform-ibm-common-utilities/':\nCould not resolve host: github.com",
	}
	for _, sample := range positiveSamples {
		assert.True(t, matchesAny(sample), "Expected retry patterns to match transient error: %s", sample)
	}

	negativeSamples := []string{
		"Error: Cluster is already registered to a BRS instance (found brs-backup-agent-test)",
		"Error: Invalid argument: no such host configured in local var",
	}
	for _, sample := range negativeSamples {
		assert.False(t, matchesAny(sample), "Expected retry patterns NOT to match fatal/unrelated error: %s", sample)
	}
}

func TestUnitValidateAdvancedPGResponse(t *testing.T) {
	const pgName = "ocp-flt-abc-adv-flt-pg"

	// Mirrors live BRS GET response (advancedConfigs: null, includeParams omits labelCombinationMethod).
	validBody := `{
		"id": "5509194922433272:1754644593890:242845",
		"name": "ocp-flt-abc-adv-flt-pg",
		"priority": "kHigh",
		"abortInBlackouts": true,
		"advancedConfigs": null,
		"kubernetesParams": {
			"objects": null,
			"sourceId": 29755,
			"labelIds": [[29764]],
			"includeParams": {
				"objects": [],
				"labelVector": null,
				"selectedResources": [
					{
						"name": "clusterroles",
						"apiGroup": "rbac.authorization.k8s.io",
						"version": "v1",
						"isClusterScoped": true,
						"kind": "ClusterRole",
						"resourceList": []
					}
				]
			},
			"excludeParams": {
				"objects": [],
				"labelVector": [{"key": "backup", "value": "skip"}],
				"labelCombinationMethod": "AND",
				"selectedResources": null
			},
			"clusterScopedResourceInclusionPolicy": "kGranularSelection"
		}
	}`
	require.NoError(t, validateAdvancedPGResponse([]byte(validBody), pgName))

	t.Run("wrong name rejected", func(t *testing.T) {
		wrongName := `{"name": "other-pg", "priority": "kHigh", "abortInBlackouts": true}`
		err := validateAdvancedPGResponse([]byte(wrongName), pgName)
		require.Error(t, err)
		assert.Contains(t, err.Error(), "name")
	})

	t.Run("swapped includeParams and excludeParams rejected", func(t *testing.T) {
		swapped := `{
			"name": "ocp-flt-abc-adv-flt-pg",
			"priority": "kHigh",
			"abortInBlackouts": true,
			"kubernetesParams": {
				"labelIds": [[29764]],
				"includeParams": {
					"labelVector": [{"key": "backup", "value": "skip"}],
					"labelCombinationMethod": "AND",
					"selectedResources": null
				},
				"excludeParams": {
					"selectedResources": [
						{"name": "clusterroles", "apiGroup": "rbac.authorization.k8s.io", "version": "v1", "isClusterScoped": true, "kind": "ClusterRole"}
					]
				},
				"clusterScopedResourceInclusionPolicy": "kGranularSelection"
			}
		}`
		err := validateAdvancedPGResponse([]byte(swapped), pgName)
		require.Error(t, err)
		assert.Contains(t, err.Error(), "includeParams.selectedResources")
	})

	t.Run("missing labelIds rejected", func(t *testing.T) {
		noLabels := `{
			"name": "ocp-flt-abc-adv-flt-pg",
			"priority": "kHigh",
			"abortInBlackouts": true,
			"kubernetesParams": {
				"labelIds": [],
				"includeParams": {
					"selectedResources": [
						{"name": "clusterroles", "apiGroup": "rbac.authorization.k8s.io", "version": "v1", "isClusterScoped": true, "kind": "ClusterRole"}
					]
				},
				"excludeParams": {
					"labelVector": [{"key": "backup", "value": "skip"}],
					"labelCombinationMethod": "AND"
				},
				"clusterScopedResourceInclusionPolicy": "kGranularSelection"
			}
		}`
		err := validateAdvancedPGResponse([]byte(noLabels), pgName)
		require.Error(t, err)
		assert.Contains(t, err.Error(), "labelIds")
	})

	t.Run("wrong priority rejected", func(t *testing.T) {
		wrongPriority := `{"name": "ocp-flt-abc-adv-flt-pg", "priority": "kMedium", "abortInBlackouts": true}`
		err := validateAdvancedPGResponse([]byte(wrongPriority), pgName)
		require.Error(t, err)
		assert.Contains(t, err.Error(), "priority")
	})

	t.Run("abortInBlackouts false rejected", func(t *testing.T) {
		noAbort := `{"name": "ocp-flt-abc-adv-flt-pg", "priority": "kHigh", "abortInBlackouts": false}`
		err := validateAdvancedPGResponse([]byte(noAbort), pgName)
		require.Error(t, err)
		assert.Contains(t, err.Error(), "abortInBlackouts")
	})

	t.Run("wrong clusterScopedResourceInclusionPolicy rejected", func(t *testing.T) {
		wrongPolicy := `{"name": "ocp-flt-abc-adv-flt-pg", "priority": "kHigh", "abortInBlackouts": true, "kubernetesParams": {"clusterScopedResourceInclusionPolicy": "kAll"}}`
		err := validateAdvancedPGResponse([]byte(wrongPolicy), pgName)
		require.Error(t, err)
		assert.Contains(t, err.Error(), "clusterScopedResourceInclusionPolicy")
	})

	t.Run("wrong excludeParams labelCombinationMethod rejected", func(t *testing.T) {
		wrongMethod := `{
			"name": "ocp-flt-abc-adv-flt-pg",
			"priority": "kHigh",
			"abortInBlackouts": true,
			"kubernetesParams": {
				"labelIds": [[29764]],
				"includeParams": {
					"selectedResources": [
						{"name": "clusterroles", "apiGroup": "rbac.authorization.k8s.io", "version": "v1", "isClusterScoped": true, "kind": "ClusterRole"}
					]
				},
				"excludeParams": {
					"labelVector": [{"key": "backup", "value": "skip"}],
					"labelCombinationMethod": "OR"
				},
				"clusterScopedResourceInclusionPolicy": "kGranularSelection"
			}
		}`
		err := validateAdvancedPGResponse([]byte(wrongMethod), pgName)
		require.Error(t, err)
		assert.Contains(t, err.Error(), "labelCombinationMethod")
	})
}
