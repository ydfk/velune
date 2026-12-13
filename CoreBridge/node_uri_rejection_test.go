package corebridge

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"testing"
	"time"

	L "github.com/metacubex/mihomo/log"
)

func TestNodeURIRejectsMalformedAndIgnoredSemantics(t *testing.T) {
	vless := "vless://" + nodeURIUUID + "@" + nodeURIServer
	for index, text := range []string{
		"https://example.invalid/subscription", "file:///private/file", "vmess://not-yet-supported",
		"vless://" + nodeURIServer, "vless://" + nodeURIUUID + "@:443", "vless://" + nodeURIUUID + "@example.invalid",
		"vless://" + nodeURIUUID + "@example.invalid:0", "vless://" + nodeURIUUID + "@example.invalid:65536",
		"vless://not-a-uuid@" + nodeURIServer, "vless://" + nodeURIUUID + ":secret@" + nodeURIServer,
		vless + "?type=ws&ed=synthetic-private-token", vless + "?type=ws&ed=-1", vless + "?type=ws&ed=65536",
		vless + "?type=ws&ed=99999999999999999999999999999", vless + "?type=grpc&ed=12", vless + "?type=ws&serviceName=dropped",
		vless + "?type=grpc&host=ignored", vless + "?type=tcp&path=ignored", vless + "?host=ignored",
		vless + "?security=tls&fp=unknown-private-token", vless + "?security=none&sni=ignored",
		vless + "?security=tls&allowInsecure=perhaps", vless + "?security=tls&pcs=wrong",
		vless + "?security=reality&pbk=wrong", vless + "?security=reality&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=badhex",
		vless + "?type=xhttp", vless + "?encryption=unsupported", vless + "?flow=unsupported",
		vless + "?packetEncoding=unknown", vless + "?headerType=fake", vless + "?method=POST", vless + "?type=ws&headerType=http",
		vless + "?extra=ignored", vless + "?type=ws&type=tcp", vless + "?sni=%zz", vless + "?sni=one;two", vless + "?sni=%0Aheader",
		vless + "/unexpected", vless + "?=emptykey", "vless://" + nodeURIUUID + "@[fe80::1%25en0]:443",
		"trojan://@" + nodeURIServer, "trojan://user:password@" + nodeURIServer, "trojan://" + nodeURIServer,
		"trojan://secret@" + nodeURIServer + "?type=http", "trojan://secret@" + nodeURIServer + "?security=none",
		"trojan://secret@" + nodeURIServer + "?unknown=ignored", "trojan://secret@" + nodeURIServer + "?type=tcp&host=ignored",
		"ss://" + nodeURIServer, "ss://not-base64@" + nodeURIServer, "ss://aes-128-gcm:@" + nodeURIServer,
		"ss://unknown:private@" + nodeURIServer, "ss://" + base64.RawStdEncoding.EncodeToString([]byte("no-at-sign")),
		"ss://" + base64.RawURLEncoding.EncodeToString([]byte{255, 254}) + "@" + nodeURIServer,
		"ss://aes-128-gcm:private@" + nodeURIServer + "?udp-over-tcp=maybe",
		"ss://aes-128-gcm:private@" + nodeURIServer + "?uot=2",
		"ss://aes-128-gcm:private@" + nodeURIServer + "?uot=1&udp-over-tcp=false",
		"ss://aes-128-gcm:private@" + nodeURIServer + "?plugin=unknown",
		"ss://aes-128-gcm:private@" + nodeURIServer + "?plugin=v2ray-plugin%3Btls%3Dtls",
		"ss://aes-128-gcm:private@" + nodeURIServer + "?plugin=v2ray-plugin%3Bmode%3Dquic",
		"ss://aes-128-gcm:private@" + nodeURIServer + "?plugin=obfs-local%3Bobfs%3Dhttp%3Bobfs%3Dtls",
	} {
		t.Run(fmt.Sprint(index), func(t *testing.T) {
			data, err := ConvertNodeURIs([]byte(text), t.TempDir())
			var typed *NodeURIError
			if len(data) != 0 || !errors.As(err, &typed) || typed.Line != 1 {
				t.Fatal("malformed or ignored semantic was accepted")
			}
			if strings.Contains(err.Error(), "private") || strings.Contains(err.Error(), "://") {
				t.Fatal("secret-bearing error")
			}
		})
	}
}
func TestNodeURIInputLimitsEncodingAndExactCount(t *testing.T) {
	valid := "vless://" + nodeURIUUID + "@" + nodeURIServer
	for _, content := range [][]byte{
		nil, []byte(" \r\n"), []byte{255}, []byte("%%%%"), []byte(strings.Repeat("a", MaxNodeURIInputSize+1)),
		[]byte(valid + "#" + strings.Repeat("x", MaxNodeURILineSize)), []byte(strings.Repeat(valid+"\n", MaxNodeURICount+1)),
		[]byte(valid + "\u0000"), []byte(valid + " raw-space"), []byte(base64.StdEncoding.EncodeToString([]byte{255, 254})),
	} {
		data, err := ConvertNodeURIs(content, t.TempDir())
		if len(data) != 0 || err == nil {
			t.Fatal("limit or encoding accepted")
		}
	}
	result := convertURIForTest(t, strings.Repeat(valid+"\n", MaxNodeURICount))
	if len(result.Nodes) != MaxNodeURICount {
		t.Fatal("exact count rejected or truncated")
	}
	if _, err := ConvertNodeURIs([]byte(valid), "relative"); err == nil {
		t.Fatal("relative core directory accepted")
	}
}
func TestNodeURIRawInputsNeverEnterUpstreamLogEvents(t *testing.T) {
	subscription := L.Subscribe()
	var mu sync.Mutex
	var events []string
	barrier := make(chan struct{})
	done := make(chan struct{})
	go func() {
		defer close(done)
		for event := range subscription {
			mu.Lock()
			events = append(events, event.Payload)
			mu.Unlock()
			if event.Payload == "velune-uri-log-barrier" {
				close(barrier)
			}
		}
	}()
	defer func() { L.UnSubscribe(subscription); <-done }()
	level := L.Level()
	marker := "synthetic-private-uri-log-marker"
	texts := []string{
		"vless://" + nodeURIUUID + "@" + nodeURIServer + "?type=ws&ed=" + marker,
		"vless://" + nodeURIUUID + "@example.invalid?type=ws&ed=" + marker,
		"vless://" + nodeURIServer + "?type=ws&ed=" + marker,
		"vless://" + nodeURIUUID + "@" + nodeURIServer + "?security=tls&fp=" + marker,
		"trojan://" + marker + "@" + nodeURIServer + "?unknown=" + marker,
		"ss://unknown:" + marker + "@" + nodeURIServer,
		"trojan://" + marker + "@" + nodeURIServer + "?sni=tls.example.invalid",
		"vmess://" + nodeURIUUID + "@" + nodeURIServer + "?type=ws&ed=" + marker,
		"vmess://" + nodeURIServer + "?type=ws&ed=" + marker,
		"hy2://" + marker + "@" + nodeURIServer,
		"tuic://" + nodeURIUUID + ":" + marker + "@" + nodeURIServer,
		"anytls://" + marker + "@" + nodeURIServer,
	}
	for _, text := range texts {
		_, err := ConvertNodeURIs([]byte(text), t.TempDir())
		if err != nil && strings.Contains(err.Error(), marker) {
			t.Fatal("raw error leaked")
		}
	}
	L.Debugln("velune-uri-log-barrier")
	select {
	case <-barrier:
	case <-time.After(2 * time.Second):
		t.Fatal("log barrier did not arrive")
	}
	mu.Lock()
	captured := strings.Join(events, "\n")
	mu.Unlock()
	if strings.Contains(captured, marker) || strings.Contains(captured, "vless://") || strings.Contains(captured, "trojan://") || strings.Contains(captured, "ss://") {
		t.Fatal("URI content entered upstream log broadcast")
	}
	if L.Level() != level {
		t.Fatal("converter mutated global logger")
	}
}
func TestNodeURIConcurrentIdentityAndRuntimeBusy(t *testing.T) {
	const count = 8
	results := make(chan error, count)
	var work sync.WaitGroup
	for index := 0; index < count; index++ {
		work.Add(1)
		go func(index int) {
			defer work.Done()
			name := fmt.Sprintf("concurrent-%d", index)
			encoded, err := ConvertNodeURIs([]byte("trojan://synthetic@"+nodeURIServer+"#"+name), t.TempDir())
			if err == nil {
				var value NodeURIConversion
				if json.Unmarshal(encoded, &value) != nil || len(value.Nodes) != 1 || value.Nodes[0].Name != name {
					err = errors.New("crossed conversion identity")
				}
			}
			results <- err
		}(index)
	}
	work.Wait()
	close(results)
	for err := range results {
		if err != nil {
			t.Fatal(err)
		}
	}
	runtime, err := StartRuntime(staticConfiguration(), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	defer runtime.Stop()
	data, err := ConvertNodeURIs([]byte("trojan://synthetic@"+nodeURIServer), t.TempDir())
	var typed *NodeURIError
	if len(data) != 0 || !errors.As(err, &typed) || typed.Code != "busy" {
		t.Fatal("conversion disturbed active runtime")
	}
	runtime.Stop()
	_ = convertURIForTest(t, "trojan://synthetic@"+nodeURIServer)
}
func FuzzNodeURIPreflight(f *testing.F) {
	for _, value := range []string{
		"vless://" + nodeURIUUID + "@" + nodeURIServer, "vless://" + nodeURIUUID + "@" + nodeURIServer + "?type=ws&ed=bad",
		"trojan://synthetic@" + nodeURIServer, "ss://YWVzLTEyOC1nY206c3ludGhldGlj@example.invalid:443",
		"ss://" + base64.RawStdEncoding.EncodeToString([]byte("aes-128-gcm:synthetic@example.invalid:443")),
		"vless://example.invalid:443", "", string([]byte{255}),
		"vmess://" + nodeURIUUID + "@" + nodeURIServer,
		"vmess://" + base64.StdEncoding.EncodeToString([]byte("{\"v\":\"2\",\"ps\":\"synthetic\",\"add\":\"example.invalid\",\"port\":443,\"id\":\""+nodeURIUUID+"\",\"net\":\"ws\",\"path\":\"/ws?ed=bad\"}")),
		"vmess://" + base64.StdEncoding.EncodeToString([]byte("{\"v\":\"2\",\"ps\":\"synthetic\",\"add\":\"example.invalid\",\"port\":443,\"id\":\""+nodeURIUUID+"\",\"net\":\"tcp\"}")),
		"hy2://synthetic@example.invalid",
		"tuic://" + nodeURIUUID + ":synthetic@" + nodeURIServer,
		"anytls://synthetic@" + nodeURIServer,
	} {
		f.Add(value)
	}
	f.Fuzz(func(t *testing.T, value string) {
		lines, err := nodeURILines([]byte(value))
		if err != nil {
			return
		}
		for _, line := range lines {
			entry, err := checkNodeURI(line.text)
			if err == nil && (entry == nil || entry.url == nil || entry.url.User == nil || entry.url.Hostname() == "") {
				t.Fatal("invalid preflight success")
			}
		}
	})
}
