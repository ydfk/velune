package corebridge

import (
	"errors"
	"testing"
)

func TestGeodataRequiresExplicitPreparation(t *testing.T) {
	for _, content := range []string{
		"rules: ['GEOIP,CN,DIRECT']",
		"rules: ['GEOSITE,cn,DIRECT']",
		"dns:\n  enable: true\n  nameserver: [127.0.0.1]\n  fallback: [127.0.0.1]",
		"dns:\n  nameserver-policy:\n    'geosite:cn': [127.0.0.1]",
		"rule-providers:\n  geo:\n    type: inline\n    behavior: classical\n    payload: ['GEOIP,CN']",
	} {
		plan, err := PlanResources([]byte(content))
		if err != nil || len(plan.Resources) != 1 || plan.Resources[0].Kind != "geodata" {
			t.Fatal("explicit Geo dependency not planned", err, plan)
		}
		if _, err := ValidateConfiguration([]byte(content), t.TempDir()); !errors.Is(err, ErrGeodataRequired) {
			t.Fatal("unprepared geodata not rejected", err)
		}
	}
}
