// ignore_for_file: deprecated_member_use
// Examples use Material until our Flutter floor reaches 3.47 (material_ui).
import 'package:flutter/material.dart';
import 'package:offline_link/offline_link.dart';

void main() => runApp(const MaterialApp(home: _Placeholder()));

class _Placeholder extends StatelessWidget {
  const _Placeholder();

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: Text('offline_link: ${Transport.values.length} transports'),
    ),
  );
}
