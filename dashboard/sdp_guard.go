// sdp_guard.go — checks on the SDP that crosses the backend for WebRTC live
// video: the viewer's offer on its way to go2rtc, and (native live, direct
// mode) go2rtc's answer on its way to the phone.
//
// These are not SDP parsers. They work line by line and fail closed: a line
// that only resembles a sensitive line (different case, extra spaces) is
// treated as that line and dropped unless it is exactly in the allowed form.
package main

import (
	"bytes"
	"errors"
	"io"
	"mime"
	"net/http"
	"net/netip"
	"regexp"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"
)

// sdpLines splits SDP text into lines. CRLF, LF and a lone CR all end a line,
// so nothing can hide behind a CR from these checks and reappear in a more
// lenient parser downstream. A final empty line (the trailing line ending) is
// dropped.
func sdpLines(b []byte) []string {
	s := strings.ReplaceAll(strings.ReplaceAll(string(b), "\r\n", "\n"), "\r", "\n")
	lines := strings.Split(s, "\n")
	if n := len(lines); n > 0 && lines[n-1] == "" {
		lines = lines[:n-1]
	}
	return lines
}

// sdpKey is the line lower-cased with all white space removed: the form the
// fail-closed checks compare against, so "A=Candidate :" and "a=candidate:"
// look the same.
func sdpKey(line string) string {
	return strings.Map(func(r rune) rune {
		if unicode.IsSpace(r) {
			return -1
		}
		return unicode.ToLower(r)
	}, line)
}

func joinSDPLines(lines []string) []byte {
	var b strings.Builder
	for _, l := range lines {
		b.WriteString(l)
		b.WriteString("\r\n")
	}
	return []byte(b.String())
}

var errViewerOffer = errors.New("the offer must have exactly one media section, m=video, with a=recvonly")

// maxViewerOfferBytes bounds a WebRTC viewer's offer on every route.
const maxViewerOfferBytes = 1 << 20

// readViewerOffer reads and checks a viewer's WHEP offer. On failure it
// returns the HTTP status and a message for the client; the offer has not
// gone anywhere.
func readViewerOffer(w http.ResponseWriter, r *http.Request) (offer []byte, status int, msg string) {
	if mt, _, err := mime.ParseMediaType(r.Header.Get("Content-Type")); err != nil || mt != "application/sdp" {
		return nil, http.StatusUnsupportedMediaType, "the offer must be sent as Content-Type: application/sdp"
	}
	offer, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxViewerOfferBytes))
	if err != nil {
		var tooLarge *http.MaxBytesError
		if errors.As(err, &tooLarge) {
			return nil, http.StatusRequestEntityTooLarge, "the offer exceeds 1 MiB"
		}
		return nil, http.StatusBadRequest, "the offer could not be read"
	}
	if !looksLikeSDP(offer) {
		return nil, http.StatusUnprocessableEntity, "the offer is not an SDP session description"
	}
	if err := checkViewerOffer(offer); err != nil {
		return nil, http.StatusUnprocessableEntity, err.Error()
	}
	return offer, 0, ""
}

// looksLikeSDP is a sanity check, not a parser: UTF-8 text without NUL bytes
// that starts with the version line and describes at least one media section.
func looksLikeSDP(b []byte) bool {
	if !utf8.Valid(b) || bytes.IndexByte(b, 0) >= 0 {
		return false
	}
	if !bytes.HasPrefix(b, []byte("v=0\r\n")) && !bytes.HasPrefix(b, []byte("v=0\n")) {
		return false
	}
	return bytes.Contains(b, []byte("\nm="))
}

// checkViewerOffer accepts only an offer that asks to receive one video
// stream: exactly one media section, it is m=video, and the only direction
// attribute anywhere is a=recvonly inside that section.
//
// go2rtc decides from the offer's directions whether a WebRTC client is a
// consumer or a PRODUCER of the stream (ExchangeSDP, IsConsumer): an offer
// that sends video (sendonly, sendrecv, or no recvonly video section) would
// publish into the camera stream the detector and recorder read.
func checkViewerOffer(offer []byte) error {
	media, directions, recvonlyInVideo := 0, 0, false
	inVideo := false
	for _, line := range sdpLines(offer) {
		key := sdpKey(line)
		switch {
		case strings.HasPrefix(key, "m="):
			media++
			inVideo = strings.HasPrefix(line, "m=video ")
			if !inVideo {
				return errViewerOffer
			}
		case key == "a=sendrecv" || key == "a=sendonly" || key == "a=recvonly" || key == "a=inactive":
			directions++
			if line == "a=recvonly" && inVideo {
				recvonlyInVideo = true
			}
		}
	}
	if media != 1 || directions != 1 || !recvonlyInVideo {
		return errViewerOffer
	}
	return nil
}

// stripOfferCandidates removes every ICE candidate from the offer (and the
// lines that only make sense with them), so go2rtc never sends connectivity
// checks to addresses a client chose. go2rtc learns the viewer as a
// peer-reflexive candidate from the viewer's own checks instead.
func stripOfferCandidates(offer []byte) (out []byte, removed int) {
	lines := sdpLines(offer)
	kept := make([]string, 0, len(lines))
	for _, line := range lines {
		key := sdpKey(line)
		if strings.HasPrefix(key, "a=candidate") || strings.HasPrefix(key, "a=end-of-candidates") ||
			strings.HasPrefix(key, "a=remote-candidates") {
			removed++
			continue
		}
		kept = append(kept, line)
	}
	return joinSDPLines(kept), removed
}

// filterDirectAnswer makes go2rtc's answer safe to hand to the phone in direct
// mode. It returns the answer with CRLF line endings and how many candidates
// it kept and dropped:
//
//   - a=candidate: only exactly-formed host candidates on host:port survive
//     (canonicalDirectCandidate); any other line whose key starts with
//     a=candidate is dropped.
//   - a=remote-candidates and a=rtcp: (which carry addresses) are dropped.
//   - a=end-of-candidates is kept only in exactly that form.
//   - c= and o= keep their place but name 0.0.0.0; look-alikes are dropped.
//
// Every other line passes unchanged.
func filterDirectAnswer(answer []byte, host netip.Addr, port int) (out []byte, kept, dropped int) {
	lines := sdpLines(answer)
	res := make([]string, 0, len(lines))
	for _, line := range lines {
		key := sdpKey(line)
		switch {
		case strings.HasPrefix(key, "a=candidate"):
			if canonicalDirectCandidate(line, host, port) {
				kept++
				res = append(res, line)
			} else {
				dropped++
			}
		case strings.HasPrefix(key, "a=remote-candidates"), strings.HasPrefix(key, "a=rtcp:"):
			// dropped
		case strings.HasPrefix(key, "a=end-of-candidates"):
			if line == "a=end-of-candidates" {
				res = append(res, line)
			}
		case strings.HasPrefix(key, "c="):
			if strings.HasPrefix(line, "c=") {
				res = append(res, "c=IN IP4 0.0.0.0")
			}
		case strings.HasPrefix(key, "o="):
			if strings.HasPrefix(line, "o=") {
				res = append(res, rewriteOrigin(line))
			}
		default:
			res = append(res, line)
		}
	}
	return joinSDPLines(res), kept, dropped
}

// rewriteOrigin keeps the origin's user, session id and version and replaces
// its address with 0.0.0.0. A malformed origin becomes a neutral one.
func rewriteOrigin(line string) string {
	f := strings.Fields(strings.TrimPrefix(line, "o="))
	if len(f) == 6 && f[3] == "IN" && sdpTokenRE.MatchString(f[0]) && digitsRE.MatchString(f[1]) && digitsRE.MatchString(f[2]) {
		return "o=" + f[0] + " " + f[1] + " " + f[2] + " IN IP4 0.0.0.0"
	}
	return "o=- 0 0 IN IP4 0.0.0.0"
}

var (
	digitsRE   = regexp.MustCompile(`^[0-9]{1,20}$`)
	iceCharsRE = regexp.MustCompile(`^[A-Za-z0-9+/]{1,256}$`)
	sdpTokenRE = regexp.MustCompile(`^[!#$%&'*+\-.0-9A-Z^_` + "`" + `a-z{|}~]{1,64}$`)
)

// canonicalDirectCandidate accepts only
//
//	a=candidate:<foundation> <component> <udp|tcp> <priority> <host> <port> typ host [<ext>...]
//
// written with single spaces, where <host> and <port> are exactly the
// configured address and port, and each extension is one of: generation,
// network-id, network-cost (digits), ufrag (ICE characters), or tcptype
// passive (TCP only, and required for TCP). Each extension appears at most
// once. raddr/rport and anything unknown are refused.
func canonicalDirectCandidate(line string, host netip.Addr, port int) bool {
	const prefix = "a=candidate:"
	if !strings.HasPrefix(line, prefix) {
		return false
	}
	f := strings.Split(line[len(prefix):], " ")
	if len(f) < 8 || (len(f)-8)%2 != 0 {
		return false
	}
	if len(f[0]) > 32 || !iceCharsRE.MatchString(f[0]) {
		return false
	}
	if c, err := strconv.Atoi(f[1]); err != nil || f[1] != strconv.Itoa(c) || c < 1 || c > 256 {
		return false
	}
	transport := f[2]
	if transport != "udp" && transport != "tcp" {
		return false
	}
	if p, err := strconv.ParseUint(f[3], 10, 32); err != nil || f[3] != strconv.FormatUint(p, 10) {
		return false
	}
	if f[4] != host.String() || f[5] != strconv.Itoa(port) || f[6] != "typ" || f[7] != "host" {
		return false
	}
	seen := map[string]bool{}
	for i := 8; i < len(f); i += 2 {
		k, v := f[i], f[i+1]
		if seen[k] {
			return false
		}
		seen[k] = true
		switch k {
		case "generation", "network-id", "network-cost":
			if !digitsRE.MatchString(v) || len(v) > 10 {
				return false
			}
		case "ufrag":
			if !iceCharsRE.MatchString(v) {
				return false
			}
		case "tcptype":
			if transport != "tcp" || v != "passive" {
				return false
			}
		default:
			return false
		}
	}
	return transport != "tcp" || seen["tcptype"]
}
