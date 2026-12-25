package main

import (
	"errors"
	"fmt"
	"net"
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
