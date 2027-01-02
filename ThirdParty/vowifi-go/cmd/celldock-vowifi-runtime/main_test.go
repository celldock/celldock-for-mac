package main

import (
	"context"
	"errors"
	"fmt"
	"net"
	"reflect"
	"strings"
	"testing"
)

func TestShouldProtectOuterIP(t *testing.T) {
	for _, value := range []string{"127.0.0.1", "127.20.30.40", "::1", "0.0.0.0", "::"} {
		if shouldProtectOuterIP(net.ParseIP(value)) {
			t.Fatalf("should not protect local address %s", value)
		}
	}
	for _, value := range []string{"1.1.1.1", "208.54.39.131", "2001:4860:4860::8888"} {
		if !shouldProtectOuterIP(net.ParseIP(value)) {
			t.Fatalf("should protect outer address %s", value)
		}
	}
}

func TestDirectEPDGCandidatesPreferIPv4AndDeduplicate(t *testing.T) {
	got := directEPDGCandidates([]net.IPAddr{
		{IP: net.ParseIP("2001:db8::1")},
		{IP: net.ParseIP("208.54.39.131")},
		{IP: net.ParseIP("208.54.39.131")},
		{IP: net.ParseIP("208.54.5.195")},
	}, 3)
	want := []string{"208.54.39.131", "208.54.5.195", "2001:db8::1"}
	if len(got) != len(want) {
		t.Fatalf("candidates=%v, want %v", got, want)
	}
	for index := range want {
		if got[index] != want[index] {
			t.Fatalf("candidates=%v, want %v", got, want)
		}
	}
}

func TestRepeatDirectEPDGCandidatesUsesCompleteRounds(t *testing.T) {
	got := repeatDirectEPDGCandidates([]string{"192.0.2.1", "192.0.2.2"}, 2)
	want := []string{"192.0.2.1", "192.0.2.2", "192.0.2.1", "192.0.2.2"}
	if len(got) != len(want) {
		t.Fatalf("candidates=%v, want %v", got, want)
	}
	for index := range want {
		if got[index] != want[index] {
			t.Fatalf("candidates=%v, want %v", got, want)
		}
	}
	if got := repeatDirectEPDGCandidates([]string{"192.0.2.1"}, 0); got != nil {
		t.Fatalf("zero rounds=%v, want nil", got)
	}
}

func TestRetryableDirectEPDGError(t *testing.T) {
	if !isRetryableDirectEPDGError(errors.New("SWU tunnel establishment failed: read udp: i/o timeout")) ||
		isRetryableDirectEPDGError(errors.New("IMS registration failed: i/o timeout")) ||
		isRetryableDirectEPDGError(errors.New("AKA authentication rejected")) {
		t.Fatal("direct ePDG retry classification changed")
	}
}

func TestPublicEPDGAddressesDropsLocalAddresses(t *testing.T) {
	got := publicEPDGAddresses([]net.IPAddr{
		{IP: net.ParseIP("127.0.0.1")},
		{IP: net.ParseIP("203.0.113.7")},
		{IP: net.ParseIP("0.0.0.0")},
	})
	if len(got) != 1 || got[0].IP.String() != "203.0.113.7" {
		t.Fatalf("addresses=%v", got)
	}
	if got := publicEPDGAddresses([]net.IPAddr{{IP: net.ParseIP("127.0.0.1")}}); len(got) != 0 {
		t.Fatalf("loopback address kept: %v", got)
	}
}

func TestClassifyEPDGResolveError(t *testing.T) {
	missing := fmt.Errorf("lookup: %w", &net.DNSError{Err: "no such host", IsNotFound: true})
	if got := classifyEPDGResolveError(missing); got != epdgUnpublishedClass {
		t.Fatalf("missing name class=%q", got)
	}
	if got := classifyEPDGResolveError(&net.DNSError{Err: "i/o timeout", IsTimeout: true}); got != "routing" {
		t.Fatalf("timeout class=%q", got)
	}
}

func TestOuterRouteSetSkipsMismatchedFamilyAndCleansUpLIFO(t *testing.T) {
	var calls [][]string
	routes := &outerRouteSet{
		iface:   "en0",
		gateway: "192.168.1.1",
		runRoute: func(_ context.Context, args ...string) ([]byte, error) {
			calls = append(calls, append([]string(nil), args...))
			return nil, nil
		},
	}

	err := routes.protectAddresses(context.Background(), []net.IPAddr{
		{IP: net.ParseIP("2001:db8::1")},
		{IP: net.ParseIP("127.0.0.1")},
		{IP: net.ParseIP("203.0.113.10")},
		{IP: net.ParseIP("203.0.113.20")},
		{IP: net.ParseIP("2001:db8::2")},
	})
	if err != nil {
		t.Fatalf("protectAddresses failed: %v", err)
	}

	wantAdds := [][]string{
		{"-n", "add", "-inet", "-host", "203.0.113.10", "192.168.1.1"},
		{"-n", "add", "-inet", "-host", "203.0.113.20", "192.168.1.1"},
	}
	if !reflect.DeepEqual(calls, wantAdds) {
		t.Fatalf("add calls=%v, want %v", calls, wantAdds)
	}

	calls = nil
	routes.cleanup(context.Background())
	wantDeletes := [][]string{
		{"-n", "delete", "-inet", "-host", "203.0.113.20", "192.168.1.1"},
		{"-n", "delete", "-inet", "-host", "203.0.113.10", "192.168.1.1"},
	}
	if !reflect.DeepEqual(calls, wantDeletes) {
		t.Fatalf("cleanup calls=%v, want %v", calls, wantDeletes)
	}

	// Second cleanup is a no-op.
	calls = nil
	routes.cleanup(context.Background())
	if len(calls) != 0 {
		t.Fatalf("second cleanup calls=%v, want none", calls)
	}
}

func TestOuterRouteSetMatchesIPv6Gateway(t *testing.T) {
	var calls [][]string
	routes := &outerRouteSet{
		iface:   "en0",
		gateway: "2001:db8::fe",
		runRoute: func(_ context.Context, args ...string) ([]byte, error) {
			calls = append(calls, append([]string(nil), args...))
			return nil, nil
		},
	}

	err := routes.protectAddresses(context.Background(), []net.IPAddr{
		{IP: net.ParseIP("203.0.113.10")},
		{IP: net.ParseIP("2001:db8::50")},
	})
	if err != nil {
		t.Fatalf("protectAddresses failed: %v", err)
	}

	wantAdds := [][]string{
		{"-n", "add", "-inet6", "-host", "2001:db8::50", "2001:db8::fe"},
	}
	if !reflect.DeepEqual(calls, wantAdds) {
		t.Fatalf("add calls=%v, want %v", calls, wantAdds)
	}

	calls = nil
	routes.cleanup(context.Background())
	wantDeletes := [][]string{
		{"-n", "delete", "-inet6", "-host", "2001:db8::50", "2001:db8::fe"},
	}
	if !reflect.DeepEqual(calls, wantDeletes) {
		t.Fatalf("cleanup calls=%v, want %v", calls, wantDeletes)
	}
}

func TestOuterRouteSetDoesNotUndoPreExistingRoutes(t *testing.T) {
	var calls [][]string
	routes := &outerRouteSet{
		iface:   "en0",
		gateway: "192.168.1.1",
		runRoute: func(_ context.Context, args ...string) ([]byte, error) {
			calls = append(calls, append([]string(nil), args...))
			if len(args) >= 5 && args[1] == "add" && args[4] == "203.0.113.10" {
				return []byte("add host 203.0.113.10: gateway 192.168.1.1: File exists\n"), errors.New("exit status 1")
			}
			return nil, nil
		},
	}

	err := routes.protectAddresses(context.Background(), []net.IPAddr{
		{IP: net.ParseIP("203.0.113.10")},
		{IP: net.ParseIP("203.0.113.20")},
	})
	if err != nil {
		t.Fatalf("protectAddresses failed: %v", err)
	}

	calls = nil
	routes.cleanup(context.Background())
	wantDeletes := [][]string{
		{"-n", "delete", "-inet", "-host", "203.0.113.20", "192.168.1.1"},
	}
	if !reflect.DeepEqual(calls, wantDeletes) {
		t.Fatalf("cleanup calls=%v, want %v (must not delete pre-existing route)", calls, wantDeletes)
	}
}

func TestOuterRouteSetDeduplicatesRepeatedAddresses(t *testing.T) {
	var calls [][]string
	routes := &outerRouteSet{
		iface:   "en0",
		gateway: "192.168.1.1",
		runRoute: func(_ context.Context, args ...string) ([]byte, error) {
			calls = append(calls, append([]string(nil), args...))
			return nil, nil
		},
	}

	if err := routes.protectAddresses(context.Background(), []net.IPAddr{
		{IP: net.ParseIP("203.0.113.10")},
		{IP: net.ParseIP("203.0.113.10")},
	}); err != nil {
		t.Fatalf("first protectAddresses failed: %v", err)
	}
	if err := routes.protectAddresses(context.Background(), []net.IPAddr{
		{IP: net.ParseIP("203.0.113.10")},
		{IP: net.ParseIP("203.0.113.20")},
	}); err != nil {
		t.Fatalf("second protectAddresses failed: %v", err)
	}

	wantAdds := [][]string{
		{"-n", "add", "-inet", "-host", "203.0.113.10", "192.168.1.1"},
		{"-n", "add", "-inet", "-host", "203.0.113.20", "192.168.1.1"},
	}
	if !reflect.DeepEqual(calls, wantAdds) {
		t.Fatalf("add calls=%v, want %v", calls, wantAdds)
	}

	calls = nil
	routes.cleanup(context.Background())
	wantDeletes := [][]string{
		{"-n", "delete", "-inet", "-host", "203.0.113.20", "192.168.1.1"},
		{"-n", "delete", "-inet", "-host", "203.0.113.10", "192.168.1.1"},
	}
	if !reflect.DeepEqual(calls, wantDeletes) {
		t.Fatalf("cleanup calls=%v, want %v", calls, wantDeletes)
	}
}

func TestOuterRouteSetHandlesMismatchedOnlyEmptyAndErrorCases(t *testing.T) {
	t.Run("all addresses mismatch gateway family", func(t *testing.T) {
		var calls [][]string
		routes := &outerRouteSet{
			iface:   "en0",
			gateway: "192.168.1.1",
			runRoute: func(_ context.Context, args ...string) ([]byte, error) {
				calls = append(calls, append([]string(nil), args...))
				return nil, nil
			},
		}
		if err := routes.protectAddresses(context.Background(), []net.IPAddr{
			{IP: net.ParseIP("2001:db8::1")},
		}); err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if len(calls) != 0 {
			t.Fatalf("calls=%v, want none", calls)
		}
	})

	t.Run("empty gateway is a no-op", func(t *testing.T) {
		var calls [][]string
		routes := &outerRouteSet{
			iface:   "en0",
			gateway: "   ",
			runRoute: func(_ context.Context, args ...string) ([]byte, error) {
				calls = append(calls, append([]string(nil), args...))
				return nil, nil
			},
		}
		if err := routes.protectAddresses(context.Background(), []net.IPAddr{
			{IP: net.ParseIP("203.0.113.10")},
		}); err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if len(calls) != 0 {
			t.Fatalf("calls=%v, want none", calls)
		}
	})

	t.Run("invalid gateway fails without invoking route", func(t *testing.T) {
		var calls [][]string
		routes := &outerRouteSet{
			iface:   "en0",
			gateway: "not-an-ip",
			runRoute: func(_ context.Context, args ...string) ([]byte, error) {
				calls = append(calls, append([]string(nil), args...))
				return nil, nil
			},
		}
		err := routes.protectAddresses(context.Background(), []net.IPAddr{
			{IP: net.ParseIP("203.0.113.10")},
		})
		if err == nil || !strings.Contains(err.Error(), "invalid outer gateway") {
			t.Fatalf("err=%v, want invalid outer gateway", err)
		}
		if len(calls) != 0 {
			t.Fatalf("calls=%v, want none", calls)
		}
	})

	t.Run("route failure leaves only previously created routes in undo", func(t *testing.T) {
		var calls [][]string
		routes := &outerRouteSet{
			iface:   "en0",
			gateway: "192.168.1.1",
			runRoute: func(_ context.Context, args ...string) ([]byte, error) {
				calls = append(calls, append([]string(nil), args...))
				if len(args) >= 5 && args[1] == "add" && args[4] == "203.0.113.20" {
					return []byte("route: writing to routing socket: Network is unreachable\n"), errors.New("exit status 1")
				}
				return nil, nil
			},
		}
		err := routes.protectAddresses(context.Background(), []net.IPAddr{
			{IP: net.ParseIP("203.0.113.10")},
			{IP: net.ParseIP("203.0.113.20")},
		})
		if err == nil || !strings.Contains(err.Error(), "Network is unreachable") {
			t.Fatalf("err=%v, want route failure", err)
		}

		calls = nil
		routes.cleanup(context.Background())
		wantDeletes := [][]string{
			{"-n", "delete", "-inet", "-host", "203.0.113.10", "192.168.1.1"},
		}
		if !reflect.DeepEqual(calls, wantDeletes) {
			t.Fatalf("cleanup calls=%v, want %v", calls, wantDeletes)
		}
	})
}
