import 'package:faro/src/core/pod.dart';
import 'package:faro/src/faro.dart';
import 'package:faro/src/session/session_activity_kind.dart';
import 'package:faro/src/session/session_manager.dart';
// Flutter 3.47 deprecates these in favour of the material_ui and cupertino_ui
// packages, which need Flutter 3.47+ and define their own widget classes. The
// SDK supports Flutter 3.32+, so it keeps detecting Flutter's own types.
// ignore: deprecated_member_use
import 'package:flutter/cupertino.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

Element? _clickTrackerElement;
const _tapAreaSizeSquared = 20 * 20.0;

class UserInteractionProperties {
  UserInteractionProperties({
    this.element,
    this.elementType,
    this.description,
    this.eventType,
  });
  Element? element;
  String? elementType;
  String? description;
  String? eventType;
}

class FaroUserInteractionWidget extends StatefulWidget {
  const FaroUserInteractionWidget({super.key, required this.child});
  final Widget child;

  @override
  StatefulElement createElement() {
    final element = super.createElement();
    _clickTrackerElement = element;
    return element;
  }

  @override
  State<FaroUserInteractionWidget> createState() =>
      _FaroUserInteractionWidgetState();
}

class _FaroUserInteractionWidgetState extends State<FaroUserInteractionWidget> {
  int? _lastPointerId;
  Offset? _lastPointerDownLocation;

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _onPointerDown,
      onPointerUp: _onPointerUp,
      onPointerCancel: _onPointerCancel,
      child: widget.child,
    );
  }

  void _onPointerDown(PointerDownEvent event) {
    _lastPointerId = event.pointer;
    _lastPointerDownLocation = event.localPosition;
  }

  void _onPointerUp(PointerUpEvent event) {
    final pointerDownLocation = _lastPointerDownLocation;
    if (pointerDownLocation == null || event.pointer != _lastPointerId) {
      return;
    }

    _clearPointer(event.pointer);
    pod
        .resolve(sessionManagerProvider)
        .checkSession(activity: SessionActivityKind.meaningful);

    final distanceOffset = Offset(
      pointerDownLocation.dx - event.localPosition.dx,
      pointerDownLocation.dy - event.localPosition.dy,
    );
    if (distanceOffset.distanceSquared < _tapAreaSizeSquared) {
      _onTapped(event.localPosition, 'tap');
    }
  }

  void _onPointerCancel(PointerCancelEvent event) {
    _clearPointer(event.pointer);
  }

  void _clearPointer(int pointer) {
    if (pointer == _lastPointerId) {
      _lastPointerId = null;
      _lastPointerDownLocation = null;
    }
  }

  void _onTapped(Offset localPosition, String tap) {
    final tappedElement = _findElementTapped(localPosition);
    if (tappedElement != null) {
      Faro().pushEvent(
        'user_interaction',
        attributes: {
          'element_type': tappedElement.elementType,
          'element_description': tappedElement.description,
          'event_type': tappedElement.eventType,
          'event': 'onClick',
        },
      );
    }
  }

  UserInteractionProperties? _findElementTapped(Offset position) {
    final rootElement = _clickTrackerElement;
    if (rootElement == null ||
        !rootElement.mounted ||
        rootElement.widget != widget) {
      return null;
    }
    final rootRenderObject = rootElement.renderObject;
    if (rootRenderObject is! RenderBox || !rootRenderObject.attached) {
      return null;
    }
    final hitRenderObjects = _hitRenderObjects(rootRenderObject, position);
    if (hitRenderObjects == null) {
      return null;
    }
    UserInteractionProperties? tappedWidget;
    void elementFind(Element element) {
      if (tappedWidget != null) {
        return;
      }
      final renderObject = element.renderObject;
      if (renderObject == null ||
          !renderObject.attached ||
          (renderObject is RenderBox && !renderObject.hasSize) ||
          (renderObject is RenderSliver && renderObject.geometry == null)) {
        return;
      }
      try {
        final transform = renderObject.getTransformTo(rootRenderObject);
        final paintBounds = MatrixUtils.transformRect(
          transform,
          renderObject.paintBounds,
        );
        if (!paintBounds.contains(position)) {
          return;
        }
      } catch (_) {
        // Geometry can be unavailable while routes are being initialized or
        // changed. Skip this subtree without interrupting the user's tap.
        return;
      }

      // Covered routes stay mounted and keep their layout, so a widget can sit
      // under the tap without receiving it. Only a widget that the tap
      // actually hit can be the tapped element.
      if (hitRenderObjects.contains(renderObject)) {
        tappedWidget = _getWidgetFromElement(element);
      }

      if (tappedWidget == null) {
        element.visitChildElements(elementFind);
      }
    }

    rootElement.visitChildElements(elementFind);
    return tappedWidget;
  }

  /// Returns the render objects that a tap at [position] hits, the same way
  /// Flutter dispatches the tap, or `null` when hit testing is unavailable.
  Set<Object>? _hitRenderObjects(RenderBox root, Offset position) {
    final result = BoxHitTestResult();
    try {
      root.hitTest(result, position: position);
    } catch (_) {
      // Geometry can be unavailable while routes are being initialized or
      // changed. Skip this tap without interrupting it.
      return null;
    }
    return {for (final entry in result.path) entry.target};
  }

  String _getElementDescription(Element element, {bool allowText = true}) {
    var description = '';
    // traverse tree to find a suiting element
    void descriptionFinder(Element element) {
      var foundDescription = false;

      final widget = element.widget;
      if (allowText && widget is Text) {
        final data = widget.data;
        if (data != null && data.isNotEmpty) {
          description = data;
          foundDescription = true;
        }
      } else if (widget is Semantics) {
        if (widget.properties.label?.isNotEmpty ?? false) {
          description = widget.properties.label!;
          foundDescription = true;
        }
      } else if (widget is Icon) {
        if (widget.semanticLabel?.isNotEmpty ?? false) {
          description = widget.semanticLabel!;
          foundDescription = true;
        }
      }

      if (!foundDescription) {
        element.visitChildren(descriptionFinder);
      }
    }

    descriptionFinder(element);
    return description;
  }

  UserInteractionProperties? _getWidgetFromElement(Element element) {
    final widget = element.widget;
    if (widget is ButtonStyleButton) {
      if (widget.enabled) {
        return UserInteractionProperties(
          element: element,
          elementType: 'ButtonStyleButton',
          description: _getElementDescription(element),
          eventType: 'onClick',
        );
      }
    } else if (widget is MaterialButton) {
      if (widget.enabled) {
        return UserInteractionProperties(
          element: element,
          elementType: 'MaterialButton',
          description: _getElementDescription(element),
          eventType: 'onClick',
        );
      }
    } else if (widget is CupertinoButton) {
      if (widget.enabled) {
        return UserInteractionProperties(
          element: element,
          elementType: 'CupertinoButton',
          description: _getElementDescription(element),
          eventType: 'onPressed',
        );
      }
    } else if (widget is PopupMenuButton) {
      if (widget.enabled) {
        return UserInteractionProperties(
          element: element,
          elementType: 'PopupMenuButton',
          description: _getElementDescription(element),
          eventType: 'onTap',
        );
      }
    } else if (widget is PopupMenuItem) {
      if (widget.enabled) {
        return UserInteractionProperties(
          element: element,
          elementType: 'PopupMenuItem',
          description: _getElementDescription(element),
          eventType: 'onTap',
        );
      }
    } else if (widget is InkWell) {
      if (widget.onTap != null) {
        return UserInteractionProperties(
          element: element,
          elementType: 'InkWell',
          description: _getElementDescription(element),
          eventType: 'onTap',
        );
      }
    } else if (widget is IconButton) {
      if (widget.onPressed != null) {
        return UserInteractionProperties(
          element: element,
          elementType: 'IconButton',
          description: _getElementDescription(element),
          eventType: 'onPressed',
        );
      }
    }
    return null;
  }
}
