package main

import "testing"

func TestLocalDNSProbe(t *testing.T) {
	for _, dns := range []map[string]interface{}{
		{},
		{"nameserver-policy": map[string]interface{}{"*.lan": "127.0.0.1:5353"}},
	} {
		hadPolicy := dns["nameserver-policy"] != nil
		for i := 0; i < 2; i++ {
			if err := configureLocalDNSProbe(dns); err != nil {
				t.Fatal(err)
			}
			policy := dns["nameserver-policy"].(map[string]interface{})
			if policy["clashfx-probe.invalid"] != "rcode://success" {
				t.Fatal("local probe missing")
			}
			if hadPolicy && policy["*.lan"] != "127.0.0.1:5353" {
				t.Fatal("existing policy changed")
			}
		}
	}
	if configureLocalDNSProbe(map[string]interface{}{"nameserver-policy": "invalid"}) == nil {
		t.Fatal("malformed policy silently replaced")
	}
}
