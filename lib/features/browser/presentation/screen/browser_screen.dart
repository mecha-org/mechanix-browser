import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:mechanix_browser/features/browser/bloc/browser_bloc.dart';
import 'package:mechanix_browser/features/browser/bloc/download/download_notification_toast.dart';
import 'package:mechanix_browser/features/browser/presentation/shortcuts/browser_keyboard_shortcuts.dart';
import 'package:mechanix_browser/features/browser/presentation/widgets/browser_bottom_bar.dart';
import 'package:mechanix_browser/features/browser/presentation/widgets/app_prompt/app_prompt_overlay.dart';
import 'package:mechanix_browser/features/browser/presentation/widgets/permission/permission_prompt_overlay.dart';
import 'package:mechanix_browser/features/browser/presentation/widgets/webview_body.dart';

class BrowserScreen extends StatefulWidget {
  const BrowserScreen({super.key});

  @override
  State<BrowserScreen> createState() => _BrowserScreenState();
}

class _BrowserScreenState extends State<BrowserScreen> {
  final _addressBarFocusNode = FocusNode(debugLabel: 'addressBar');

  @override
  void initState() {
    super.initState();
    context.read<BrowserBloc>().add(BrowserInitialized());
    _addressBarFocusNode.addListener(_onAddressBarFocusChanged);
  }

  void _onAddressBarFocusChanged() => setState(() {});

  @override
  void dispose() {
    _addressBarFocusNode.removeListener(_onAddressBarFocusChanged);
    _addressBarFocusNode.dispose();
    super.dispose();
  }

  double? _baseHeight;
  bool _keyboardWasOpen = false;

  @override
  Widget build(BuildContext context) {
    final viewInsets = MediaQuery.of(context).viewInsets;
    final size = MediaQuery.of(context).size;
    // Track the maximum height seen while no OSK is present.
    if (viewInsets.bottom == 0) {
      if (_baseHeight == null || size.height > _baseHeight!) {
        _baseHeight = size.height;
      }
    }

    // The bar rides above the on-screen keyboard only while its own address
    // bar is being typed in; a keyboard opened for the page leaves it hidden
    // at the bottom.
    final keyboardOpen = viewInsets.bottom > 0;
    final typingInAddressBar = _addressBarFocusNode.hasFocus;
    // A keyboard opened by the page hides the bar, which stays hidden once
    // the keyboard closes (the home page keeps it).
    if (keyboardOpen && !_keyboardWasOpen && !typingInAddressBar) {
      final bloc = context.read<BrowserBloc>();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !bloc.state.isHomePage) {
          bloc.add(const BrowserBottomBarVisibilityChanged(false));
        }
      });
    }
    _keyboardWasOpen = keyboardOpen;

    return BlocBuilder<BrowserBloc, BrowserState>(
      builder: (context, state) {
        return BrowserKeyboardShortcuts(
          addressBarFocusNode: _addressBarFocusNode,
          child: Scaffold(
            // Disable default Scaffold resizing to prevent the entire body
            // from squashing when the software keyboard pops up.
            resizeToAvoidBottomInset: false,
            body: Stack(
              children: [
                LayoutBuilder(
                  builder: (context, constraints) {
                    // Use the largest height captured to keep webview stable
                    final targetHeight = _baseHeight ?? constraints.maxHeight;
                    return SizedBox(
                      width: constraints.maxWidth,
                      height: constraints.maxHeight,
                      child: OverflowBox(
                        minHeight: targetHeight,
                        maxHeight: targetHeight,
                        alignment: Alignment.topCenter,
                        child: state.isInitialized
                            ? const BrowserWebviewBody()
                            : const Center(child: CircularProgressIndicator()),
                      ),
                    );
                  },
                ),
                // Positioned bottom bar; floats above the software keyboard
                // while the address bar is being typed in.
                // Animated so the bar glides with the keyboard instead of
                // jumping when it opens or closes.
                AnimatedPositioned(
                  duration: const Duration(milliseconds: 300),
                  curve: Curves.easeOutCubic,
                  left: 0,
                  right: 0,
                  bottom: typingInAddressBar ? viewInsets.bottom : 0,
                  child: AnimatedSlide(
                    offset: state.isBottomBarVisible &&
                            (!keyboardOpen || typingInAddressBar)
                        ? Offset.zero
                        : const Offset(0, 1),
                    duration: const Duration(milliseconds: 250),
                    curve: Curves.easeInOut,
                    child: SizedBox(
                      height: 72.0,
                      child: BrowserBottomBar(
                        addressBarFocusNode: _addressBarFocusNode,
                      ),
                    ),
                  ),
                ),

                // Camera/mic/location/... prompt for the active tab, shown
                // above the bottom bar.
                const PermissionPromptOverlay(),
                // "Open in app?" for an intent: link the active tab followed.
                const AppPromptOverlay(),
                const DownloadNotificationOverlay(),
              ],
            ),
          ),
        );
      },
    );
  }
}
