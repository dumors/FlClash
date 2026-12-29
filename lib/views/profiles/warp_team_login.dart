import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Team sign-in inside the app: the success page's redirect to the
/// com.cloudflare.warp scheme is intercepted (and its button read
/// directly), so the enrollment token returns without copy-paste.
class WarpTeamLoginView extends StatefulWidget {
  const WarpTeamLoginView({super.key, required this.team});

  final String team;

  @override
  State<WarpTeamLoginView> createState() => _WarpTeamLoginViewState();
}

class _WarpTeamLoginViewState extends State<WarpTeamLoginView> {
  var _done = false;

  void _finish(String? input) {
    if (_done || input == null) {
      return;
    }
    final enrollment = parseWarpTeamEnrollment(input);
    if (enrollment == null) {
      return;
    }
    _done = true;
    Navigator.of(context).pop(enrollment.token);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      title: widget.team,
      body: InAppWebView(
        initialUrlRequest: URLRequest(
          url: WebUri('https://${widget.team}.cloudflareaccess.com/warp'),
        ),
        initialSettings: InAppWebViewSettings(
          javaScriptEnabled: true,
          useShouldOverrideUrlLoading: true,
        ),
        shouldOverrideUrlLoading: (controller, action) async {
          final url = action.request.url?.toString() ?? '';
          if (url.startsWith('com.cloudflare.warp://')) {
            _finish(url);
            return NavigationActionPolicy.CANCEL;
          }
          return NavigationActionPolicy.ALLOW;
        },
        onLoadStop: (controller, url) async {
          final onclick = await controller.evaluateJavascript(
            source:
                "document.getElementById('redirect-button')"
                "?.getAttribute('onclick') ?? ''",
          );
          _finish(onclick?.toString());
        },
      ),
    );
  }
}
