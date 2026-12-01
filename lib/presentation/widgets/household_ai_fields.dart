import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../../application/household_ai_service.dart';
import '../../domain/inventory/calendar_date.dart';

Future<bool> confirmHousehold(
  BuildContext context, {
  required String title,
  required String body,
  String action = '确认',
}) async =>
    await showDialog<bool>(
      context: context,
      builder:
          (context) => AlertDialog(
            title: Text(title),
            content: Text(body),
            scrollable: true,
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(action),
              ),
            ],
          ),
    ) ==
    true;

Future<XFile?> pickHouseholdPhoto(BuildContext context) async {
  final source = await showModalBottomSheet<ImageSource>(
    context: context,
    builder:
        (context) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.camera_alt_outlined),
                title: const Text('拍照'),
                onTap: () => Navigator.pop(context, ImageSource.camera),
              ),
              ListTile(
                leading: const Icon(Icons.photo_library_outlined),
                title: const Text('从相册选择'),
                onTap: () => Navigator.pop(context, ImageSource.gallery),
              ),
            ],
          ),
        ),
  );
  if (source == null || !context.mounted) return null;
  return ImagePicker().pickImage(source: source, imageQuality: 86);
}

void householdNotice(BuildContext context, String message) {
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
}

String? validateHouseholdDate(String? value, {bool required = false}) {
  final text = value?.trim() ?? '';
  if (text.isEmpty) return required ? '请输入日期' : null;
  try {
    if (CalendarDate.decode(text).year < 1) return '请输入有效日期';
    return null;
  } on FormatException {
    return '请输入有效日期（YYYY-MM-DD）';
  }
}

String rowText(HouseholdRow row, String field, {int limit = 255}) {
  final value = row[field];
  return value is String
      ? HouseholdAiService.limitedText(value.trim(), limit)
      : '';
}

Widget householdField(
  TextEditingController controller,
  String label, {
  int maxLength = 255,
  int lines = 1,
  TextInputType? keyboardType,
  String? Function(String?)? validator,
}) => Padding(
  padding: const EdgeInsets.only(bottom: 12),
  child: TextFormField(
    controller: controller,
    maxLength: maxLength,
    minLines: lines,
    maxLines: lines == 1 ? 1 : lines + 3,
    keyboardType: keyboardType,
    decoration: InputDecoration(labelText: label, counterText: ''),
    validator: validator,
  ),
);
