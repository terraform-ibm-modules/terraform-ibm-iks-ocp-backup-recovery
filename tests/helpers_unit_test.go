package test

import (
	"testing"

	"github.com/stretchr/testify/assert"
)

func TestExtractSchematicStringOutput(t *testing.T) {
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

func TestExtractSchematicMapOutput(t *testing.T) {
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
