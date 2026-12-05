/// The two Dart programs the browser bridge runs on the project's host: Dart is there wherever a Flutter app is,
/// where Python or `nc` may not be.
enum BrowserBridgeScripts {
    /// Frames over standard input and output: a kind byte, a 4-byte connection id and a 4-byte length, big-endian,
    /// then the payload.
    ///
    ///     host → Mac   H  hello: the control port, as text
    ///                  L  a browser wants launching: its arguments as JSON, by the wrapper's connection id
    ///                  X  that wrapper ended
    ///                  O  a connection came to a port the Mac asked to have (payload: the port)
    ///     Mac → host   R  the launch's answer, JSON, for the wrapper
    ///                  P  listen on 127.0.0.1:<port> here and pass its connections to the Mac
    ///                  O  connect to 127.0.0.1:<port> here for the Mac's connection id
    ///     both         D  data for a connection      C  the connection closed
    static let relay = #"""
    import 'dart:async';
    import 'dart:convert';
    import 'dart:io';
    import 'dart:typed_data';

    final sockets = <int, Socket>{};
    final pending = <int, List<List<int>>>{};
    final controls = <int, Socket>{};
    var next = 1;

    void send(int kind, int id, List<int> payload) {
      final header = ByteData(9)..setUint8(0, kind)..setUint32(1, id)..setUint32(5, payload.length);
      stdout.add(header.buffer.asUint8List());
      stdout.add(payload);
    }

    void pipe(int id, Socket socket) {
      sockets[id] = socket;
      for (final data in pending.remove(id) ?? const <List<int>>[]) { socket.add(data); }
      socket.listen((data) => send(0x44, id, data), onDone: () { if (sockets.remove(id) != null) send(0x43, id, const []); socket.destroy(); },
          onError: (_) { if (sockets.remove(id) != null) send(0x43, id, const []); socket.destroy(); }, cancelOnError: true);
    }

    Future<void> main() async {
      final control = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      control.listen((socket) {
        final id = next++;
        controls[id] = socket;
        var line = <int>[];
        var asked = false;
        socket.listen((data) {
          if (asked) return;
          line.addAll(data);
          final end = line.indexOf(10);
          if (end < 0) return;
          asked = true;
          send(0x4C, id, line.sublist(0, end));
        }, onDone: () { controls.remove(id); send(0x58, id, const []); }, onError: (_) {});
      });
      send(0x48, 0, utf8.encode('${control.port}'));

      final buffer = BytesBuilder(copy: false);
      var bytes = Uint8List(0);
      await for (final chunk in stdin) {
        buffer.add(chunk);
        bytes = Uint8List.fromList([...bytes, ...buffer.takeBytes()]);
        while (bytes.length >= 9) {
          final view = ByteData.sublistView(bytes);
          final kind = view.getUint8(0), id = view.getUint32(1), length = view.getUint32(5);
          if (bytes.length < 9 + length) break;
          final payload = bytes.sublist(9, 9 + length);
          bytes = bytes.sublist(9 + length);
          handle(kind, id, payload);
        }
      }
      exit(0);
    }

    void handle(int kind, int id, Uint8List payload) {
      switch (kind) {
        case 0x52: // R
          final socket = controls[id];
          if (socket != null) { socket.add(payload); socket.add(const [10]); }
        case 0x50: // P
          final port = int.parse(utf8.decode(payload));
          ServerSocket.bind(InternetAddress.loopbackIPv4, port).then((server) {
            server.listen((socket) {
              final id = next++;
              send(0x4F, id, utf8.encode('$port'));
              pipe(id, socket);
            });
          }, onError: (_) {});
        case 0x4F: // O
          pending[id] = [];
          Socket.connect(InternetAddress.loopbackIPv4, int.parse(utf8.decode(payload))).then((socket) => pipe(id, socket),
              onError: (_) { pending.remove(id); send(0x43, id, const []); });
        case 0x44: // D
          final socket = sockets[id];
          if (socket != null) { socket.add(payload); } else { pending[id]?.add(payload); }
        case 0x43: // C
          pending.remove(id);
          sockets.remove(id)?.destroy();
      }
    }
    """#

    /// What Flutter starts as Chrome (`CHROME_EXECUTABLE`): it hands its arguments to the bridge, says where
    /// DevTools listen as Chrome would, and lives until Flutter stops it. With a `--inside=<chromium>` first, the
    /// browser runs here and the Mac only gets the app's page; otherwise the Mac runs Chrome.
    static let chrome = #"""
    import 'dart:async';
    import 'dart:convert';
    import 'dart:io';

    Future<void> main(List<String> arguments) async {
      final control = int.parse(arguments[0]);
      var rest = arguments.sublist(1);
      String? inside;
      if (rest.isNotEmpty && rest.first.startsWith('--inside=')) { inside = rest.first.substring(9); rest = rest.sublist(1); }
      final socket = await Socket.connect(InternetAddress.loopbackIPv4, control);
      socket.add(utf8.encode('${jsonEncode({'arguments': rest, 'inside': inside != null})}\n'));
      // Read without letting go of the socket: its closing tells the Mac this browser is done.
      final reply = Completer<String>();
      final received = <int>[];
      socket.listen((data) {
        received.addAll(data);
        final end = received.indexOf(10);
        if (end >= 0 && !reply.isCompleted) reply.complete(utf8.decode(received.sublist(0, end)));
      }, onDone: () { if (!reply.isCompleted) reply.complete('{"error":"AI Studio’s browser bridge closed."}'); });
      final answer = jsonDecode(await reply.future) as Map<String, dynamic>;
      if (answer['error'] != null) { stderr.writeln(answer['error']); exit(1); }
      Process? browser;
      if (inside != null) {
        browser = await Process.start(inside, ['--headless=new', '--no-sandbox', '--disable-gpu', '--disable-dev-shm-usage', ...rest]);
        browser.stdout.drain<void>();
        browser.stderr.listen(stderr.add);
      } else {
        stderr.writeln('DevTools listening on ${answer['ws']}');
      }
      void end(ProcessSignal _) { browser?.kill(); socket.destroy(); exit(0); }
      ProcessSignal.sigterm.watch().listen(end);
      ProcessSignal.sigint.watch().listen(end);
      if (browser != null) { final code = await browser.exitCode; socket.destroy(); exit(code); }
    }
    """#
}
