// snooze_ticket.go — proxy-side verification of the notifier's short-lived
// signed action tickets (mirror of notifier/snooze_ticket.go).
//
// The ntfy button URL travels through a public ntfy topic, so it carries a
// per-push HMAC-signed ticket instead of a reusable secret:
//
//	v1.<exp_unix>.<nonce_hex>.<hmac_hex>
//	hmac = HMAC-SHA256(secret, "v1." + exp + "." + nonce)
//
// verifySnoozeTicket recomputes the MAC (constant-time) and checks the expiry.
// A ticket read off the public topic is useless once expired (minutes).
package main

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"strconv"
	"strings"
	"time"
)

// verifySnoozeTicket reports whether ticket is a valid, unexpired action ticket
// under secret at time now. An empty secret or ticket is always invalid (the
// action route stays closed until both sides are configured).
func verifySnoozeTicket(secret, ticket string, now time.Time) bool {
	if secret == "" || ticket == "" {
		return false
	}
	// Split into payload ("v1.<exp>.<nonce>") and the trailing MAC.
	i := strings.LastIndexByte(ticket, '.')
	if i < 0 {
		return false
	}
	payload, gotMAC := ticket[:i], ticket[i+1:]
	parts := strings.Split(payload, ".")
	if len(parts) != 3 || parts[0] != "v1" {
		return false
	}
	// Constant-time MAC check before trusting any field.
	wantMAC := snoozeTicketMAC(secret, payload)
	if !hmac.Equal([]byte(gotMAC), []byte(wantMAC)) {
		return false
	}
	exp, err := strconv.ParseInt(parts[1], 10, 64)
	if err != nil {
		return false
	}
	return now.Unix() < exp
}

// snoozeTicketMAC computes the hex HMAC-SHA256 of payload under secret. It MUST
// match the notifier's mintSnoozeTicket scheme byte-for-byte.
func snoozeTicketMAC(secret, payload string) string {
	m := hmac.New(sha256.New, []byte(secret))
	m.Write([]byte(payload))
	return hex.EncodeToString(m.Sum(nil))
}
