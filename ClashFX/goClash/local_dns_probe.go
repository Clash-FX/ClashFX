package main

import "errors"

func configureLocalDNSProbe(dns map[string]interface{}) error {
	// Resolve the protocol probe inside Mihomo even with use-hosts disabled.
	// Only the generated TUN configuration gets this exact reserved name.
	policy, ok := dns["nameserver-policy"].(map[string]interface{})
	if !ok && dns["nameserver-policy"] != nil {
		return errors.New("dns.nameserver-policy must be a mapping")
	}
	if policy == nil {
		policy = make(map[string]interface{})
	}
	policy["clashfx-probe.invalid"] = "rcode://success"
	dns["nameserver-policy"] = policy
	return nil
}
