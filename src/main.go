// hy2shim: TCP/UDP transparent-proxy shim + DNS relay. Memory-bounded:
// connection/session caps, splice zero-copy TCP relay, pooled UDP buffers,
// no per-connection logging. UDP arrives via mangle TPROXY (original dst in
// IP_ORIGDSTADDR cmsg) and leaves via SOCKS5 UDP ASSOCIATE to hysteria.
package main

import (
	"bufio"
	"encoding/binary"
	"errors"
	"io"
	"log"
	"net"
	"os"
	"runtime"
	"sort"
	"strings"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"
)

const (
	tcpListenAddr = ":12347"
	shimPort      = "12347"
	udpListenPort = 12347
	dnsListenAddr = "127.0.0.1:5353"
	dnsUpstream   = "8.8.8.8:53"
	maxTCP        = 128
	maxDNS        = 16
	maxUDP        = 128
	udpIdle       = 60 * time.Second
	soOriginalDst = 80
	solIP         = 0
	ipTransparent = 19
	ipRecvOrigDst = 20
	ipOrigDst     = 20
)

var (
	socksAddr = envOr("HY2SHIM_SOCKS", "127.0.0.1:1080")
	tcpSem    = make(chan struct{}, maxTCP)
	dnsSem    = make(chan struct{}, maxDNS)
)

func envOr(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}

func originalDst(c *net.TCPConn) (string, error) {
	rc, err := c.SyscallConn()
	if err != nil {
		return "", err
	}
	var addr string
	var oerr error
	err = rc.Control(func(fd uintptr) {
		var raw syscall.RawSockaddrInet4
		size := uint32(syscall.SizeofSockaddrInet4)
		_, _, errno := syscall.Syscall6(syscall.SYS_GETSOCKOPT, fd, solIP, soOriginalDst,
			uintptr(unsafe.Pointer(&raw)), uintptr(unsafe.Pointer(&size)), 0)
		if errno != 0 {
			oerr = errno
			return
		}
		ip := net.IPv4(raw.Addr[0], raw.Addr[1], raw.Addr[2], raw.Addr[3])
		pb := (*[2]byte)(unsafe.Pointer(&raw.Port))
		addr = net.JoinHostPort(ip.String(), strconv.Itoa(int(binary.BigEndian.Uint16(pb[:]))))
	})
	if err != nil {
		return "", err
	}
	return addr, oerr
}

func socksDial(dst string, timeout time.Duration) (net.Conn, error) {
	c, err := net.DialTimeout("tcp", socksAddr, timeout)
	if err != nil {
		return nil, err
	}
	fail := func(e error) (net.Conn, error) { c.Close(); return nil, e }
	host, portStr, err := net.SplitHostPort(dst)
	if err != nil {
		return fail(err)
	}
	ip := net.ParseIP(host).To4()
	if ip == nil {
		return fail(errors.New("socks non-ipv4"))
	}
	p, err := strconv.Atoi(portStr)
	if err != nil {
		return fail(err)
	}
	c.SetDeadline(time.Now().Add(timeout))
	// greeting+request in one write: one RTT saved per connection
	req := []byte{0x05, 0x01, 0x00, 0x05, 0x01, 0x00, 0x01, ip[0], ip[1], ip[2], ip[3], byte(p >> 8), byte(p)}
	if _, err := c.Write(req); err != nil {
		return fail(err)
	}
	var buf [2]byte
	if _, err := io.ReadFull(c, buf[:]); err != nil {
		return fail(err)
	}
	if buf[0] != 0x05 || buf[1] != 0x00 {
		return fail(errors.New("socks greeting"))
	}
	var head [4]byte
	if _, err := io.ReadFull(c, head[:]); err != nil {
		return fail(err)
	}
	if head[1] != 0 {
		return fail(errors.New("socks refused"))
	}
	var skip int64
	switch head[3] {
	case 0x01:
		skip = 6
	case 0x03:
		lb := make([]byte, 1)
		if _, err := io.ReadFull(c, lb); err != nil {
			return fail(err)
		}
		skip = int64(lb[0]) + 2
	case 0x04:
		skip = 18
	default:
		return fail(errors.New("socks atyp"))
	}
	if _, err := io.CopyN(io.Discard, c, skip); err != nil {
		return fail(err)
	}
	c.SetDeadline(time.Time{})
	return c, nil
}

func relay(a, b net.Conn) {
	done := make(chan struct{}, 2)
	cp := func(dst, src net.Conn) {
		// io.Copy (not CopyBuffer): both ends are *net.TCPConn with no
		// deadline (socksDial clears it, accepted conn never sets one),
		// so Go takes the splice(2) zero-copy path on Linux. A user
		// buffer would force copy through userspace and pin 32KiB/conn.
		io.Copy(dst, src)
		if tc, ok := dst.(*net.TCPConn); ok {
			tc.CloseWrite()
		}
		done <- struct{}{}
	}
	go cp(a, b)
	go cp(b, a)
	<-done
	select {
	case <-done:
	case <-time.After(15 * time.Second):
	}
}

// tuneTCP: NoDelay and TCP keepalive so silently-dead peers (power
// loss, NAT expiry) release their tcpSem slot instead of holding it
// forever. Socket buffers are left to kernel autotuning: pinning them
// to 8KiB capped single-stream throughput at window/RTT (~400Kbps on
// YouTube, measured 2026-12-17). Keepalive probes only fire on idle
// conns and don't disturb the splice relay path.
func tuneTCP(c *net.TCPConn) {
	c.SetNoDelay(true)
	c.SetKeepAliveConfig(net.KeepAliveConfig{
		Enable:   true,
		Idle:     60 * time.Second,
		Interval: 15 * time.Second,
		Count:    4,
	})
}

func handleTCP(c *net.TCPConn) {
	defer c.Close()
	defer func() { <-tcpSem }()
	dst, err := originalDst(c)
	if err != nil {
		return
	}
	if h, p, err := net.SplitHostPort(dst); err == nil && p == shimPort &&
		(h == "127.0.0.1" || net.ParseIP(h).IsPrivate()) {
		return
	}
	tuneTCP(c)
	up, err := socksDial(dst, 10*time.Second)
	if err != nil {
		return
	}
	defer up.Close()
	if tc, ok := up.(*net.TCPConn); ok {
		tuneTCP(tc)
	}
	relay(c, up)
}

func serveTCP() {
	ln, err := net.Listen("tcp", tcpListenAddr)
	if err != nil {
		log.Fatalf("listen tcp: %v", err)
	}
	for {
		c, err := ln.Accept()
		if err != nil {
			time.Sleep(100 * time.Millisecond)
			continue
		}
		tc, ok := c.(*net.TCPConn)
		if !ok {
			c.Close()
			continue
		}
		select {
		case tcpSem <- struct{}{}:
			go handleTCP(tc)
		default:
			c.Close() // over limit: reject fast, protect memory
		}
	}
}

// --- DNS dual-query auto split (2026-12-16, ChinaDNS/v2rayN style) ---
// Same query asked to domestic DNS direct (223.5.5.5) and Google via
// tunnel; domestic answer used only if its A records are in chnroute
// (direct), otherwise Google answer (proxied). Manual bypass domains
// ask domestic only. No manual list maintenance for the common case.

var (
	cnDNSAddr   = envOr("HY2SHIM_CN_DNS", "223.5.5.5:53")
	chnRanges   [][2]uint32 // sorted [start,end], ~3860 entries = 30KB
	bypassNames []string
)

func loadChnroute() {
	f, err := os.Open(envOr("HY2SHIM_CHNROUTE", "/etc/chnroute.ipset"))
	if err != nil {
		log.Printf("dns chnroute load: %v (dual-query off, google only)", err)
		return
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		fields := strings.Fields(sc.Text())
		if len(fields) != 3 || fields[0] != "add" {
			continue
		}
		_, ipnet, err := net.ParseCIDR(fields[2])
		if err != nil {
			continue
		}
		ip4 := ipnet.IP.To4()
		if ip4 == nil {
			continue
		}
		start := binary.BigEndian.Uint32(ip4)
		ones, bits := ipnet.Mask.Size()
		if bits != 32 {
			continue
		}
		end := start | (uint32(1)<<(32-ones) - 1)
		if ones == 0 {
			end = 0xffffffff
		}
		chnRanges = append(chnRanges, [2]uint32{start, end})
	}
	sort.Slice(chnRanges, func(i, j int) bool { return chnRanges[i][0] < chnRanges[j][0] })
}

func loadBypassNames() {
	b, err := os.ReadFile(envOr("HY2SHIM_BYPASS", "/etc/hy2bypass.domains"))
	if err != nil {
		return
	}
	for _, line := range strings.Split(string(b), "\n") {
		if line = strings.TrimSpace(strings.ToLower(line)); line != "" {
			bypassNames = append(bypassNames, line)
		}
	}
}

func inChnroute(ip net.IP) bool {
	ip4 := ip.To4()
	if ip4 == nil || len(chnRanges) == 0 {
		return false
	}
	v := binary.BigEndian.Uint32(ip4)
	i := sort.Search(len(chnRanges), func(i int) bool { return chnRanges[i][1] >= v })
	return i < len(chnRanges) && chnRanges[i][0] <= v && v <= chnRanges[i][1]
}

// queryNameType extracts qname/qtype from a DNS query packet.
func queryNameType(q []byte) (string, uint16, bool) {
	if len(q) < 13 {
		return "", 0, false
	}
	off := 12
	var labels []string
	for off < len(q) {
		l := int(q[off])
		if l == 0 {
			off++
			break
		}
		if l > 63 || off+1+l > len(q) {
			return "", 0, false
		}
		labels = append(labels, string(q[off+1:off+1+l]))
		off += 1 + l
	}
	if off+4 > len(q) {
		return "", 0, false
	}
	return strings.ToLower(strings.Join(labels, ".")), binary.BigEndian.Uint16(q[off:]), true
}

func isBypassName(name string) bool {
	for _, d := range bypassNames {
		if name == d || strings.HasSuffix(name, "."+d) {
			return true
		}
	}
	return false
}

// answerIPs returns A-record IPs from a DNS response.
func answerIPs(r []byte) []net.IP {
	if len(r) < 12 {
		return nil
	}
	qd := int(binary.BigEndian.Uint16(r[4:]))
	an := int(binary.BigEndian.Uint16(r[6:]))
	off := 12
	skipName := func() bool {
		for off < len(r) {
			l := int(r[off])
			if l == 0 {
				off++
				return true
			}
			if l&0xc0 == 0xc0 {
				off += 2
				return off <= len(r)
			}
			off += 1 + l
		}
		return false
	}
	for i := 0; i < qd; i++ {
		if !skipName() || off+4 > len(r) {
			return nil
		}
		off += 4
	}
	var ips []net.IP
	for i := 0; i < an; i++ {
		if !skipName() || off+10 > len(r) {
			break
		}
		typ := binary.BigEndian.Uint16(r[off:])
		rdlen := int(binary.BigEndian.Uint16(r[off+8:]))
		off += 10
		if off+rdlen > len(r) {
			break
		}
		if typ == 1 && rdlen == 4 {
			ips = append(ips, net.IPv4(r[off], r[off+1], r[off+2], r[off+3]))
		}
		off += rdlen
	}
	return ips
}

func queryDomestic(q []byte) ([]byte, error) {
	c, err := net.DialTimeout("udp", cnDNSAddr, 2*time.Second)
	if err != nil {
		return nil, err
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(2 * time.Second))
	if _, err := c.Write(q); err != nil {
		return nil, err
	}
	buf := make([]byte, 4096)
	n, err := c.Read(buf)
	if err != nil {
		return nil, err
	}
	return buf[:n], nil
}

func queryGoogle(q []byte) ([]byte, error) {
	c, err := socksDial(dnsUpstream, 5*time.Second)
	if err != nil {
		return nil, err
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(5 * time.Second))
	frame := make([]byte, 2+len(q))
	binary.BigEndian.PutUint16(frame, uint16(len(q)))
	copy(frame[2:], q)
	if _, err := c.Write(frame); err != nil {
		return nil, err
	}
	var lb [2]byte
	if _, err := io.ReadFull(c, lb[:]); err != nil {
		return nil, err
	}
	n := int(binary.BigEndian.Uint16(lb[:]))
	if n > 4096 {
		return nil, errors.New("dns resp too big")
	}
	resp := make([]byte, n)
	if _, err := io.ReadFull(c, resp); err != nil {
		return nil, err
	}
	return resp, nil
}

func handleDNS(pc net.PacketConn, addr net.Addr, q []byte) {
	defer func() { <-dnsSem }()
	name, qtype, ok := queryNameType(q)
	// manual exception or no chnroute data: single-source paths
	if ok && isBypassName(name) {
		if resp, err := queryDomestic(q); err == nil {
			pc.WriteTo(resp, addr)
			return
		}
	}
	if !ok || qtype != 1 || len(chnRanges) == 0 {
		if resp, err := queryGoogle(q); err == nil {
			pc.WriteTo(resp, addr)
		}
		return
	}
	type result struct {
		resp []byte
		err  error
	}
	cnCh := make(chan result, 1)
	go func() { r, e := queryDomestic(q); cnCh <- result{r, e} }()
	ggCh := make(chan result, 1)
	go func() { r, e := queryGoogle(q); ggCh <- result{r, e} }()

	// domestic first: valid only if A answers are in chnroute
	select {
	case cn := <-cnCh:
		if cn.err == nil {
			ips := answerIPs(cn.resp)
			if len(ips) > 0 && inChnroute(ips[0]) {
				pc.WriteTo(cn.resp, addr)
				return
			}
		}
	case <-time.After(1500 * time.Millisecond):
	}
	if gg := <-ggCh; gg.err == nil {
		pc.WriteTo(gg.resp, addr)
		return
	}
	// google failed: fall back to domestic if it eventually answers
	// with a chnroute IP (never serve a polluted foreign answer)
	select {
	case cn := <-cnCh:
		if cn.err == nil {
			if ips := answerIPs(cn.resp); len(ips) > 0 && inChnroute(ips[0]) {
				pc.WriteTo(cn.resp, addr)
			}
		}
	case <-time.After(500 * time.Millisecond):
	}
}

func serveDNS() {
	pc, err := net.ListenPacket("udp", dnsListenAddr)
	if err != nil {
		log.Fatalf("listen dns: %v", err)
	}
	buf := make([]byte, 4096)
	for {
		n, addr, err := pc.ReadFrom(buf)
		if err != nil {
			return
		}
		select {
		case dnsSem <- struct{}{}:
			q := make([]byte, n)
			copy(q, buf[:n])
			go handleDNS(pc, addr, q)
		default:
		}
	}
}

// --- UDP transparent forwarding (TPROXY -> SOCKS5 UDP ASSOCIATE) ---

var dnsBufPool = sync.Pool{New: func() any { b := make([]byte, 4096); return &b }}

var udpBufPool = sync.Pool{New: func() any { b := make([]byte, 8192); return &b }}

type udpKey struct {
	srcIP   [4]byte
	srcPort int
	dstIP   [4]byte
	dstPort int
}

type udpSession struct {
	key     udpKey
	client  syscall.SockaddrInet4
	dstIP   [4]byte
	dstPort int
	relay   *net.UDPConn
	assoc   net.Conn
	replyFd int
	last    atomic.Int64
	once    sync.Once
}

var (
	udpMu       sync.Mutex
	udpSessions = make(map[udpKey]*udpSession)
	udpCreating = make(map[udpKey]struct{})
)

func sendUDP(s *udpSession, dstIP [4]byte, dstPort int, payload []byte) {
	s.last.Store(time.Now().UnixNano())
	encp := udpBufPool.Get().(*[]byte)
	enc := (*encp)[:10+len(payload)]
	enc[0], enc[1], enc[2], enc[3] = 0, 0, 0, 0x01
	copy(enc[4:8], dstIP[:])
	binary.BigEndian.PutUint16(enc[8:10], uint16(dstPort))
	copy(enc[10:], payload)
	s.relay.Write(enc)
	udpBufPool.Put(encp)
}

func (s *udpSession) close() {
	s.once.Do(func() {
		udpMu.Lock()
		delete(udpSessions, s.key)
		udpMu.Unlock()
		s.relay.Close()
		s.assoc.Close()
		syscall.Close(s.replyFd)
	})
}

func socksUDPAssociate() (net.Conn, *net.UDPAddr, error) {
	c, err := net.DialTimeout("tcp", socksAddr, 5*time.Second)
	if err != nil {
		return nil, nil, err
	}
	fail := func(e error) (net.Conn, *net.UDPAddr, error) { c.Close(); return nil, nil, e }
	c.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := c.Write([]byte{0x05, 0x01, 0x00, 0x05, 0x03, 0x00, 0x01, 0, 0, 0, 0, 0, 0}); err != nil {
		return fail(err)
	}
	buf := make([]byte, 2)
	if _, err := io.ReadFull(c, buf); err != nil {
		return fail(err)
	}
	if buf[0] != 0x05 || buf[1] != 0x00 {
		return fail(errors.New("socks greeting"))
	}
	head := make([]byte, 4)
	if _, err := io.ReadFull(c, head); err != nil {
		return fail(err)
	}
	if head[1] != 0 {
		return fail(errors.New("socks udp associate refused"))
	}
	var ip net.IP
	switch head[3] {
	case 0x01:
		b := make([]byte, 4)
		if _, err := io.ReadFull(c, b); err != nil {
			return fail(err)
		}
		ip = net.IPv4(b[0], b[1], b[2], b[3])
	case 0x03:
		lb := make([]byte, 1)
		if _, err := io.ReadFull(c, lb); err != nil {
			return fail(err)
		}
		b := make([]byte, int(lb[0]))
		if _, err := io.ReadFull(c, b); err != nil {
			return fail(err)
		}
		ip = net.ParseIP(string(b))
	case 0x04:
		b := make([]byte, 16)
		if _, err := io.ReadFull(c, b); err != nil {
			return fail(err)
		}
		ip = net.IP(b)
	default:
		return fail(errors.New("socks atyp"))
	}
	pb := make([]byte, 2)
	if _, err := io.ReadFull(c, pb); err != nil {
		return fail(err)
	}
	c.SetDeadline(time.Time{})
	if ip == nil || ip.IsUnspecified() {
		host, _, _ := net.SplitHostPort(socksAddr)
		ip = net.ParseIP(host)
	}
	return c, &net.UDPAddr{IP: ip, Port: int(binary.BigEndian.Uint16(pb))}, nil
}

func newUDPSession(key udpKey, client syscall.SockaddrInet4, dstIP [4]byte, dstPort int) (*udpSession, error) {
	assoc, relayAddr, err := socksUDPAssociate()
	if err != nil {
		return nil, err
	}
	relay, err := net.DialUDP("udp", nil, relayAddr)
	if err != nil {
		assoc.Close()
		return nil, err
	}
	// Reply socket bound to the original destination (IP_TRANSPARENT) so
	// the client sees replies coming from the server it addressed.
	fd, err := syscall.Socket(syscall.AF_INET, syscall.SOCK_DGRAM, 0)
	if err != nil {
		assoc.Close()
		relay.Close()
		return nil, err
	}
	syscall.SetsockoptInt(fd, solIP, ipTransparent, 1)
	syscall.SetsockoptInt(fd, syscall.SOL_SOCKET, syscall.SO_REUSEADDR, 1)
	if err := syscall.Bind(fd, &syscall.SockaddrInet4{Addr: dstIP, Port: dstPort}); err != nil {
		syscall.Close(fd)
		assoc.Close()
		relay.Close()
		return nil, err
	}
	s := &udpSession{key: key, client: client, dstIP: dstIP, dstPort: dstPort,
		relay: relay, assoc: assoc, replyFd: fd}
	s.last.Store(time.Now().UnixNano())
	go s.readRelay()
	go func() { // association TCP closing ends the session (RFC 1928)
		io.Copy(io.Discard, assoc)
		s.close()
	}()
	return s, nil
}

func (s *udpSession) readRelay() {
	defer s.close()
	bufp := udpBufPool.Get().(*[]byte)
	defer udpBufPool.Put(bufp)
	buf := *bufp
	for {
		deadline := time.Unix(0, s.last.Load()).Add(udpIdle)
		s.relay.SetReadDeadline(deadline)
		n, err := s.relay.Read(buf)
		if err != nil {
			if time.Since(time.Unix(0, s.last.Load())) < udpIdle {
				time.Sleep(50 * time.Millisecond) // avoid busy-loop on ICMP errors
				continue
			}
			return
		}
		if n < 10 || buf[2] != 0 { // RSV + FRAG must be zero
			continue
		}
		var hdr int
		switch buf[3] {
		case 0x01:
			hdr = 10
		case 0x03:
			hdr = 7 + int(buf[4])
		case 0x04:
			hdr = 22
		default:
			continue
		}
		if n <= hdr {
			continue
		}
		s.last.Store(time.Now().UnixNano())
		syscall.Sendto(s.replyFd, buf[hdr:n], 0, &s.client)
	}
}

func serveUDP() {
	fd, err := syscall.Socket(syscall.AF_INET, syscall.SOCK_DGRAM, 0)
	if err != nil {
		log.Printf("udp socket: %v (udp forwarding off)", err)
		return
	}
	if err := syscall.SetsockoptInt(fd, solIP, ipTransparent, 1); err != nil {
		log.Printf("udp IP_TRANSPARENT: %v (udp forwarding off)", err)
		return
	}
	syscall.SetsockoptInt(fd, solIP, ipRecvOrigDst, 1)
	syscall.SetsockoptInt(fd, syscall.SOL_SOCKET, syscall.SO_REUSEADDR, 1)
	if err := syscall.Bind(fd, &syscall.SockaddrInet4{Port: udpListenPort}); err != nil {
		log.Printf("udp bind: %v (udp forwarding off)", err)
		return
	}
	bufp := udpBufPool.Get().(*[]byte)
	buf := *bufp
	oob := make([]byte, 64)
	for {
		n, oobn, _, from, err := syscall.Recvmsg(fd, buf, oob, 0)
		if err != nil {
			time.Sleep(50 * time.Millisecond)
			continue
		}
		src, ok := from.(*syscall.SockaddrInet4)
		if !ok || n == 0 {
			continue
		}
		// original destination from IP_ORIGDSTADDR cmsg
		var dstIP [4]byte
		dstPort := 0
		// manual cmsg walk: ParseSocketControlMessage allocs per packet
		for off := 0; off+16 <= oobn; {
			clen := int(binary.LittleEndian.Uint32(oob[off:]))
			if clen < 16 || off+clen > oobn {
				break
			}
			lvl := int32(binary.LittleEndian.Uint32(oob[off+4:]))
			typ := int32(binary.LittleEndian.Uint32(oob[off+8:]))
			if lvl == solIP && typ == ipOrigDst && clen >= 24 {
				d := oob[off+16:]
				copy(dstIP[:], d[4:8])
				dstPort = int(binary.BigEndian.Uint16(d[2:4]))
			}
			off += (clen + 3) &^ 3
		}
		if dstPort == 0 || dstPort == 53 {
			continue // DNS stays on the 5353 split resolver, never proxied raw
		}
		if dstIP[0] == 10 || dstIP[0] == 127 || dstIP[0] >= 224 ||
			(dstIP[0] == 172 && dstIP[1]&0xf0 == 16) ||
			(dstIP[0] == 192 && dstIP[1] == 168) ||
			(dstIP[0] == 169 && dstIP[1] == 254) {
			continue // private/loopback/multicast/link-local, no alloc
		}
		key := udpKey{srcIP: src.Addr, srcPort: src.Port, dstIP: dstIP, dstPort: dstPort}
		if n > 8182 {
			continue // enc buffer is 8192 incl. 10-byte SOCKS header
		}
		// Session create (SOCKS UDP ASSOCIATE, up to 5s when Hy2 is
		// down) must not hold udpMu or stall this recv loop: mark
		// creating under lock, create in a goroutine, drop repeats.
		udpMu.Lock()
		s := udpSessions[key]
		if s == nil {
			if _, ok := udpCreating[key]; ok || len(udpSessions)+len(udpCreating) >= maxUDP {
				udpMu.Unlock()
				continue // creating already, or session cap
			}
			udpCreating[key] = struct{}{}
			udpMu.Unlock()
			payload := make([]byte, n)
			copy(payload, buf[:n])
			srcCopy := *src
			go func() {
				ns, err := newUDPSession(key, srcCopy, dstIP, dstPort)
				udpMu.Lock()
				delete(udpCreating, key)
				if err == nil {
					udpSessions[key] = ns
				}
				udpMu.Unlock()
				if err == nil {
					sendUDP(ns, dstIP, dstPort, payload)
				}
			}()
			continue
		}
		udpMu.Unlock()
		sendUDP(s, dstIP, dstPort, buf[:n])
	}
}

func main() {
	log.SetFlags(0)
	if runtime.NumCPU() > 2 {
		runtime.GOMAXPROCS(2) // shim is I/O bound; cap scheduler threads
	}
	loadChnroute()
	loadBypassNames()
	go serveDNS()
	go serveUDP()
	serveTCP()
}
