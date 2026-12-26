import 'package:flutter/material.dart';

class ImmichTitleText extends StatelessWidget {
  final double fontSize;

  const ImmichTitleText({super.key, this.fontSize = 48});

  @override
  Widget build(BuildContext context) => Text(
    'Fotos',
    textAlign: TextAlign.center,
    style: TextStyle(
      fontSize: fontSize,
      height: 1.2,
      fontWeight: FontWeight.w500,
      letterSpacing: -0.02 * fontSize,
      color: Theme.of(context).colorScheme.onSurface,
    ),
  );
}
