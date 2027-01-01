import 'dart:convert';
import 'dart:io';

class TextResponse {
  const TextResponse(this.data, this.statusCode);

  final String? data;
  final int statusCode;
}

/// Minimal HTTP for WARP registration and the VPNGate list; the
/// running TUN/proxy carries it unless [sendJson] asks direct.
class Request {
  Future<TextResponse> getTextResponseForUrl(String url) =>
      _send('GET', url, const {}, null, false);

  Future<TextResponse> sendJson(
    String method,
    String url, {
    Map<String, String> headers = const {},
    String? body,
    bool direct = false,
  }) => _send(method, url, headers, body, direct);

  Future<TextResponse> _send(
    String method,
    String url,
    Map<String, String> headers,
    String? body,
    bool direct,
  ) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    if (direct) {
      client.findProxy = (_) => 'DIRECT';
    }
    try {
      final request = await client.openUrl(method, Uri.parse(url));
      headers.forEach(request.headers.set);
      if (body != null) {
        request.write(body);
      }
      final response = await request.close().timeout(
        const Duration(seconds: 30),
      );
      final text = await response.transform(utf8.decoder).join();
      return TextResponse(text, response.statusCode);
    } finally {
      client.close(force: true);
    }
  }
}

final request = Request();
