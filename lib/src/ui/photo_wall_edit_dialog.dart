import 'package:flutter/material.dart';

import 'picker_route_completion.dart';

/// Uses the photo-wall host's two-action confirmation appearance.
Future<bool?> showPhotoWallEditDialog(BuildContext context,
        {PickerChildRoutes? routes}) =>
    showPickerDialog<bool>(
      routes: routes,
      context: context,
      useRootNavigator: false,
      barrierColor: const Color(0x99000000),
      builder: (context) {
        const line = Color(0xffe6e6e6);
        final medium = Theme.of(context).platform == TargetPlatform.android
            ? FontWeight.w600
            : FontWeight.w500;

        Widget action(String label, {required bool confirm}) => Expanded(
              child: TextButton(
                key: confirm ? const Key('preview-confirm-static-edit') : null,
                onPressed: () {
                  if (ModalRoute.of(context)?.isCurrent == true) {
                    Navigator.pop(context, confirm);
                  }
                },
                style: TextButton.styleFrom(
                  shape: const RoundedRectangleBorder(),
                  minimumSize: const Size(0, 50),
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  foregroundColor: confirm
                      ? const Color(0xff13bdc0)
                      : const Color(0xff666666),
                  textStyle: TextStyle(
                      fontSize: 17,
                      fontWeight: confirm ? medium : FontWeight.w400),
                ),
                child: Text(label, textAlign: TextAlign.center),
              ),
            );

        return Dialog(
          backgroundColor: Colors.white,
          surfaceTintColor: Colors.transparent,
          elevation: 0,
          clipBehavior: Clip.antiAlias,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(13)),
          child: SizedBox(
            width: 281,
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 32, 24, 24),
                child: Text('编辑将关闭实况效果',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontSize: 16,
                        fontWeight: medium,
                        color: const Color(0xff1a1a1a))),
              ),
              const Divider(height: .5, thickness: .5, color: line),
              IntrinsicHeight(
                child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      action('取消', confirm: false),
                      const VerticalDivider(
                          width: .5, thickness: .5, color: line),
                      action('继续编辑', confirm: true),
                    ]),
              ),
            ]),
          ),
        );
      },
    );
