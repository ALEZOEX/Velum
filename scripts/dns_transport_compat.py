"""Isolate request cancellation from the lifetime of sing-box 1.12.12 UDP DNS."""
import hashlib
from pathlib import Path


SOURCE = 'dns/transport/udp.go'
SOURCE_HASH = 'c61c09b29a3cae26d6712b3ed66c86c3af2c1d4791e8cadc04d50f7011c12032'


def patch_dns_transport(module: Path):
    """Apply only to a full, verified private copy of the pinned module."""
    path = module / SOURCE
    original = path.read_bytes()
    if hashlib.sha256(original).hexdigest() != SOURCE_HASH:
        raise SystemExit('Review UDP DNS lifecycle against the pinned source')
    source = original.decode()

    def change(before, after):
        nonlocal source
        if source.count(before) != 1:
            raise SystemExit('Unexpected UDP DNS transport source')
        source = source.replace(before, after)

    # The router reuses a transport after Close on network changes. Detach
    # the exact socket under the lock before interrupting its pending reads.
    change('\tudpSize      int\n', '')
    change('\tdone         chan struct{}\n', '')
    change('\t\tudpSize:          2048,\n', '')
    change('\t\t},\n\t\tdone: make(chan struct{}),\n', '\t\t},\n')
    change('''\tdefer t.access.Unlock()
\tclose(t.done)
\tt.done = make(chan struct{})
\treturn nil''', '''\tconn := t.conn
\tt.conn = nil
\tt.access.Unlock()
\tif conn != nil {
\t\tconn.Close(os.ErrClosed)
\t}
\treturn nil''')
    change('\tcase <-t.done:\n\t\treturn nil, os.ErrClosed\n', '')

    # Use one fixed receive buffer per open upstream. A larger EDNS request
    # must neither race the reader nor invalidate other requests on the socket.
    change('''\tt.access.Lock()
\tif edns0Opt := message.IsEdns0(); edns0Opt != nil {
\t\tif udpSize := int(edns0Opt.UDPSize()); udpSize > t.udpSize {
\t\t\tt.udpSize = udpSize
\t\t\tclose(t.done)
\t\t\tt.done = make(chan struct{})
\t\t}
\t}
\tt.access.Unlock()
''', '')
    change('''\tfor {
\t\tbuffer := buf.NewSize(t.udpSize)
\t\t_, err := buffer.ReadOnceFrom(conn)
\t\tif err != nil {
\t\t\tbuffer.Release()''', '''\tvar packet [65535]byte
\tfor {
\t\tn, err := conn.Read(packet[:])
\t\tif err != nil {''')
    change('err = message.Unpack(buffer.Bytes())\n\t\tbuffer.Release()', 'err = message.Unpack(packet[:n])')

    # Reserve the socket inside open(), not later when publishing a DNS ID.
    # Otherwise a concurrent timeout can close a just-acquired socket. Retire
    # an idle socket on timeout so an unreachable upstream can be redialled.
    change('\tqueryId   uint16\n', '\tqueryId   uint16\n\tpending   int // guarded by UDPTransport.access\n')
    change('\t\t\treturn t.conn, nil', '\t\t\tt.conn.pending++\n\t\t\treturn t.conn, nil')
    change('\t\tConn:      conn,', '\t\tConn:      conn,\n\t\tpending:   1,')
    change('\tbuffer := buf.NewSize(1 + message.Len())', '''\tvar canceled error
\tdefer func() {
\t\tt.access.Lock()
\t\tconn.pending--
\t\tdiscard := canceled != nil && conn.pending == 0 && t.conn == conn
\t\tif discard {
\t\t\tt.conn = nil
\t\t}
\t\tt.access.Unlock()
\t\tif discard {
\t\t\tconn.Close(canceled)
\t\t}
\t}()
\tbuffer := buf.NewSize(1 + message.Len())''')
    change('conn.Close(ctx.Err())\n\t\treturn nil, ctx.Err()', 'canceled = ctx.Err()\n\t\treturn nil, canceled')
    change('\t\tclose(c.done)\n\t})\n\tc.Conn.Close()', '\t\tclose(c.done)\n\t\tc.Conn.Close()\n\t})')
    path.write_bytes(source.encode())
