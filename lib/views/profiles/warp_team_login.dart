import 'dart:io';

import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_windows/webview_windows.dart';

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
  WebViewController? _mobileController;
  WebviewController? _windowsController;

  String get _url => 'https://${widget.team}.cloudflareaccess.com/warp';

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
  void initState() {
    super.initState();
    if (Platform.isWindows) {
      _initWindows();
    } else {
      _mobileController = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setNavigationDelegate(
          NavigationDelegate(
            onNavigationRequest: (request) {
              if (request.url.startsWith('com.cloudflare.warp://')) {
                _finish(request.url);
                return NavigationDecision.prevent;
              }
              return NavigationDecision.navigate;
            },
            onPageFinished: (_) async {
              final onclick = await _mobileController
                  ?.runJavaScriptReturningResult(
                    "document.getElementById('redirect-button')"
                    "?.getAttribute('onclick') ?? ''",
                  );
              _finish(onclick?.toString());
            },
          ),
        )
        ..loadRequest(Uri.parse(_url));
    }
  }

  Future<void> _initWindows() async {
    final controller = WebviewController();
    _windowsController = controller;
    await controller.initialize();
    controller.url.listen((url) {
      if (url.startsWith('com.cloudflare.warp://')) {
        _finish(url);
      }
    });
    controller.loadingState.listen((state) async {
      if (state == LoadingState.navigationCompleted) {
        try {
          final onclick = await controller.executeScript(
            "document.getElementById('redirect-button')"
            "?.getAttribute('onclick') ?? ''",
          );
          _finish(onclick?.toString());
        } catch (_) {
          // The redirect intercept still catches the token.
        }
      }
    });
    await controller.loadUrl(_url);
    if (mounted) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _windowsController?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      title: widget.team,
      body: Platform.isWindows
          ? (_windowsController?.value.isInitialized ?? false)
                ? Webview(_windowsController!)
                : const SizedBox.shrink()
          : WebViewWidget(controller: _mobileController!),
    );
  }
}
