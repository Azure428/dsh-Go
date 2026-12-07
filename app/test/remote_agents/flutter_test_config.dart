// [custom:remote-agents]
// Pure protocol unit tests do not render widgets or require system CJK fonts.

import 'dart:async';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  await testMain();
}
