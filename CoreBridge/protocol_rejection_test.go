package corebridge

import (
	"context"
	"crypto/x509"
	"errors"
	"io"
	"net"
	"net/netip"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	C "github.com/metacubex/mihomo/constant"
	TV5 "github.com/metacubex/mihomo/transport/tuic/v5"
	"github.com/metacubex/quic-go"
)

// 先确认实际握手拒绝，再核对虚拟 IP 流量未转发，避免把普通超时当作认证证据。
func verifyModernPeerRejection(t *testing.T, fixture *modernProtocolFixture, runtime *Runtime, mutation string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	metadata := &C.Metadata{NetWork: C.TCP, Type: C.INNER, DstIP: netip.MustParseAddr("192.0.2.20"), DstPort: 443}
	conn, err := runtime.configuration.Proxies["fixture"].DialContext(ctx, metadata)
	if conn != nil {
		defer conn.Close()
		if deadlineErr := conn.SetDeadline(time.Now().Add(2 * time.Second)); deadlineErr != nil {
			t.Fatal(deadlineErr)
		}
		_, err = conn.Write([]byte("synthetic rejection proof"))
		if err == nil {
			response := make([]byte, 32)
			_, err = conn.Read(response)
		}
	}
	var networkError net.Error
	if err == nil || (errors.As(err, &networkError) && networkError.Timeout()) || errors.Is(err, context.DeadlineExceeded) {
		t.Fatal("expected an observed peer rejection, not a successful transfer or timeout")
	}
	switch mutation {
	case "wrong-server-name":
		var hostname x509.HostnameError
		if !errors.As(err, &hostname) {
			t.Fatalf("expected certificate hostname rejection, received %T: %v", err, err)
		}
	case "untrusted-certificate":
		var unknown x509.UnknownAuthorityError
		if !errors.As(err, &unknown) {
			t.Fatalf("expected certificate trust rejection, received %T: %v", err, err)
		}
	case "wrong-password":
		switch {
		case fixture.isSS():
			if !errors.Is(err, io.EOF) && !errors.Is(err, io.ErrUnexpectedEOF) && !errors.Is(err, syscall.ECONNRESET) {
				t.Fatalf("expected encrypted TCP peer to close without an echo: %v", err)
			}
		case fixture.isHysteria():
			// 固定上游用有限前缀返回 HTTP 认证回复；只用于受控测试，不作为产品错误解析器。
			status, parseErr := strconv.Atoi(strings.TrimPrefix(err.Error(), "authentication failed, status code: "))
			if !strings.HasPrefix(err.Error(), "authentication failed, status code: ") || parseErr != nil || status < 400 || status > 599 {
				t.Fatalf("expected HTTP authentication rejection, received %T: %v", err, err)
			}
		default:
			var rejected *quic.ApplicationError
			if !errors.As(err, &rejected) || !rejected.Remote || rejected.ErrorCode != TV5.AuthenticationFailed {
				t.Fatalf("expected TUIC authentication rejection, received %T: %v", err, err)
			}
		}
	}
}
