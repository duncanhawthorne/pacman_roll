import 'package:flame/components.dart';

import '../components/base_component.dart';
import '../custom_game.dart';

/// Non-web stub for [MouseMove] so native tests and desktop builds compile
/// without importing `package:web/web.dart`.
class MouseMove extends BaseComponent with HasGameRef<CustomGame> {
  late final CustomGame game = gameRef;

  void requestPointerLockIfAllowed() {}

  void exitPointerLock() {}
}
