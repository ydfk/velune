package corebridge

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"sync"
	"testing"

	"github.com/metacubex/mihomo/component/mmdb"
	"github.com/oschwald/maxminddb-golang"
	"go.yaml.in/yaml/v3"
)

func TestGeoDependenciesIncludeLogicalDNSAndLateClassicalRules(t *testing.T) {
	for _, item := range []struct {
		source string
		names  []string
	}{
		{"rules: ['AND,((GEOSITE,cn),(GEOIP,CN)),DIRECT','IP-ASN,64512,DIRECT']", []string{"asn", "geosite", "mmdb"}},
		{"geodata-mode: true\nrules: ['SRC-GEOIP,CN,DIRECT','SRC-IP-ASN,64512,DIRECT']", []string{"asn", "geoip"}},
		{"rules: ['GEOIP,LAN,DIRECT']", []string{}},
		{"dns: {enable: true, nameserver: [127.0.0.1], fallback: [127.0.0.1], fallback-filter: {geoip: false, geosite: [cn]}}", []string{"geosite"}},
		{"proxies: [{name: 'geosite:private',type: ss,server: geoip.example.test,port: 1,cipher: aes-128-gcm,password: 'geosite:secret'}]", []string{}},
		{"sniffer: {skip-domain: ['geosite:cn']}", []string{"geosite"}},
	} {
		plan, err := PlanResources([]byte(item.source))
		if err != nil {
			t.Fatal(err, item.source)
		}
		names := []string{}
		for _, request := range plan.Resources {
			names = append(names, request.Name)
		}
		if !reflect.DeepEqual(names, item.names) {
			t.Fatal("Geo discovery changed", names, item.names)
		}
	}
	source := []byte("geodata-mode: true\nrule-providers:\n routes: {type: file, path: routes.yaml, behavior: classical}\nrules: ['RULE-SET,routes,DIRECT','MATCH,REJECT']\n")
	directory := stagedResources(t, source, map[string][]byte{"rule": []byte("payload: ['AND,((GEOSITE,cn),(GEOIP,CN))']")})
	initial, err := PlanResources(source)
	if err != nil || len(initial.Resources) != 1 {
		t.Fatal(err)
	}
	late, err := PlanResourcesWithInputs(source, directory)
	if err != nil || len(late.Resources) != 2 {
		t.Fatal("late Geo not discovered", err, late)
	}
	for _, request := range late.Resources {
		stageGeoFixture(t, directory, request.Name, geoFixture(t, request.Name))
	}
	compiled, err := CompileResourceConfiguration(source, directory)
	if err != nil {
		t.Fatal("late Geo cannot compile", err)
	}
	var document map[string]any
	if yaml.Unmarshal(compiled, &document) != nil {
		t.Fatal("frozen YAML invalid")
	}
	if !bytes.Contains(compiled, []byte("AND,((GEOSITE,cn),(GEOIP,CN))")) {
		t.Fatal("classical Geo semantics rewritten")
	}
	urls, ok := document["geox-url"].(map[string]any)
	if !ok || len(urls) != 4 || document["geo-auto-update"] != false {
		t.Fatal("implicit Geo updates not disabled")
	}
	for _, value := range urls {
		if value != "" {
			t.Fatal("download URL retained")
		}
	}
	marker, err := decodeGeoManifest(compiled)
	if err != nil || len(marker.Files) != 2 {
		t.Fatal("Geo manifest missing", err)
	}
	frozenPlan, err := PlanResources(compiled)
	if err != nil || len(frozenPlan.Resources) != 2 {
		t.Fatal("frozen assets no longer explicit", err)
	}
	for _, r := range frozenPlan.Resources {
		if r.Type != "file" {
			t.Fatal("frozen Geo requires HTTP")
		}
	}
}

func TestGeoManifestAndStagedBytesRejectTamperingWithoutLeakingScopes(t *testing.T) {
	source := geoSource("mmdb", "GEOIP,CN")
	compiled, directory := compileGeoFixture(t, source)
	file := filepath.Join(directory, "resources", resourceFilename("geodata", "mmdb"))
	data, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	changed := bytes.Clone(data)
	changed[len(changed)-1] ^= 1
	os.WriteFile(file, changed, 0600)
	if _, err := ValidateConfiguration(compiled, directory); !errors.Is(err, ErrResource) {
		t.Fatal("tampered frozen Geo accepted", err)
	}
	if _, err := CompileResourceConfiguration(compiled, directory); !errors.Is(err, ErrResource) {
		t.Fatal("frozen manifest digest ignored", err)
	}
	leftovers, _ := filepath.Glob(filepath.Join(directory, "geo-session-*"))
	if len(leftovers) != 0 {
		t.Fatal("failed Geo leaked runtime directories")
	}
	os.Remove(file)
	outside := filepath.Join(directory, "outside")
	os.WriteFile(outside, data, 0600)
	os.Symlink(outside, file)
	if _, err := ValidateConfiguration(compiled, directory); !errors.Is(err, ErrResource) {
		t.Fatal("linked Geo accepted", err)
	}
	os.Remove(file)
	os.WriteFile(file, data, 0600)
	for _, mutation := range []func(map[string]any){
		func(d map[string]any) { d["velune-geodata"].(map[string]any)["schema-version"] = 2 },
		func(d map[string]any) {
			m := d["velune-geodata"].(map[string]any)
			m["files"] = append(m["files"].([]any), m["files"].([]any)[0])
		},
		func(d map[string]any) { d["velune-geodata"].(map[string]any)["unexpected"] = true },
		func(d map[string]any) { d["rules"] = []string{"MATCH,DIRECT"} },
	} {
		var document map[string]any
		yaml.Unmarshal(compiled, &document)
		mutation(document)
		bad, _ := yaml.Marshal(document)
		if _, err := ValidateConfiguration(bad, directory); !errors.Is(err, ErrResource) {
			t.Fatal("invalid Geo manifest accepted", err)
		}
	}
	runtime, err := StartRuntime(compiled, directory, "")
	if err != nil {
		t.Fatal("failure poisoned later start", err)
	}
	runtime.Stop()
}

func TestEmbeddedMMDBOwnershipRejectsBusyAndRetiredRelease(t *testing.T) {
	coreMu.Lock()
	defer coreMu.Unlock()
	if _, err := mmdb.BindReaders(nil, nil); err == nil {
		t.Fatal("empty reader ownership accepted")
	}
	open := func() *maxminddb.Reader {
		r, err := maxminddb.FromBytes(geoFixture(t, "mmdb"))
		if err != nil {
			t.Fatal(err)
		}
		return r
	}
	first, second := open(), open()
	release, err := mmdb.BindReaders(first, nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := mmdb.BindReaders(second, nil); err == nil {
		t.Fatal("active reader replaced")
	}
	release()
	release()
	next, err := mmdb.BindReaders(second, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer next()
	release()
	third := open()
	defer third.Close()
	if _, err := mmdb.BindReaders(third, nil); err == nil {
		t.Fatal("retired release cleared current reader")
	}
}

func TestGeoPlanningDefaultsRemainIndependentOfActiveDATMode(t *testing.T) {
	compiled, directory := compileGeoFixture(t, geoSource("geoip", "GEOIP,CN"))
	var group sync.WaitGroup
	errorsChannel := make(chan error, 1)
	group.Go(func() {
		for range 100 {
			plan, err := PlanResources([]byte("rules: ['GEOIP,CN,DIRECT']"))
			if err != nil || len(plan.Resources) != 1 || plan.Resources[0].Name != "mmdb" {
				select {
				case errorsChannel <- fmt.Errorf("mode inherited: %v", err):
				default:
				}
				return
			}
		}
	})
	for range 8 {
		runtime, err := StartRuntime(compiled, directory, "")
		if err != nil {
			t.Fatal(err)
		}
		runtime.Stop()
	}
	group.Wait()
	select {
	case err := <-errorsChannel:
		t.Fatal(err)
	default:
	}
}
