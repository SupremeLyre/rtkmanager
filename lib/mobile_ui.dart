import 'package:material_ui/material_ui.dart';

/// Shared visual language for phone and desktop tools: blue and functional.
ThemeData mobileTheme(ThemeData base) {
  final colors = base.colorScheme;
  final isTouch =
      base.platform == TargetPlatform.android ||
      base.platform == TargetPlatform.iOS;
  final shape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(12),
    side: BorderSide(color: colors.outlineVariant.withValues(alpha: .55)),
  );
  return base.copyWith(
    scaffoldBackgroundColor: colors.surfaceContainerLowest,
    appBarTheme: base.appBarTheme.copyWith(
      backgroundColor: colors.surfaceContainerLowest,
      surfaceTintColor: Colors.transparent,
      toolbarHeight: 52,
      titleTextStyle: base.textTheme.titleMedium?.copyWith(
        color: colors.onSurface,
        fontWeight: FontWeight.w700,
        fontSize: 17,
      ),
    ),
    cardTheme: CardThemeData(
      elevation: 0,
      margin: EdgeInsets.zero,
      color: colors.surfaceContainerLow,
      shape: shape,
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: isTouch ? const Size(48, 48) : const Size(44, 40),
        padding: EdgeInsets.symmetric(
          horizontal: isTouch ? 16 : 14,
          vertical: isTouch ? 10 : 8,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: isTouch ? const Size(48, 48) : const Size(44, 40),
        padding: EdgeInsets.symmetric(
          horizontal: isTouch ? 14 : 12,
          vertical: isTouch ? 10 : 8,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        minimumSize: isTouch ? const Size(48, 48) : const Size(44, 38),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: colors.surfaceContainerLow,
      isDense: true,
      contentPadding: EdgeInsets.symmetric(
        horizontal: 12,
        vertical: isTouch ? 12 : 10,
      ),
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: colors.outlineVariant),
      ),
    ),
    dividerTheme: DividerThemeData(color: colors.outlineVariant),
  );
}

class MobileIconTile extends StatelessWidget {
  const MobileIconTile(
    this.icon, {
    super.key,
    this.size = 38,
    this.active = false,
  });
  final IconData icon;
  final double size;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return ExcludeSemantics(
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: active ? colors.primary : colors.primaryContainer,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Icon(
          icon,
          size: (size * 0.54).clamp(16.0, 24.0),
          color: active ? colors.onPrimary : colors.onPrimaryContainer,
        ),
      ),
    );
  }
}

class MobilePanel extends StatelessWidget {
  const MobilePanel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(12),
  });
  final Widget child;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return SizedBox(
      width: double.infinity,
      child: Material(
        color: colors.surfaceContainerLow,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: colors.outlineVariant.withValues(alpha: .55)),
        ),
        clipBehavior: Clip.antiAlias,
        child: Padding(padding: padding, child: child),
      ),
    );
  }
}

class MobileSectionTitle extends StatelessWidget {
  const MobileSectionTitle(
    this.title, {
    super.key,
    required this.icon,
    this.trailing,
  });
  final String title;
  final IconData icon;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 14, bottom: 8),
    child: Row(
      children: [
        ExcludeSemantics(
          child: Icon(
            icon,
            size: 18,
            color: Theme.of(context).colorScheme.primary,
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            title,
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
          ),
        ),
        ?trailing,
      ],
    ),
  );
}

class MobileStatusChip extends StatelessWidget {
  const MobileStatusChip(
    this.label, {
    super.key,
    required this.icon,
    this.emphasized = false,
  });
  final String label;
  final IconData icon;
  final bool emphasized;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final foreground = emphasized
        ? colors.onPrimaryContainer
        : colors.onSurfaceVariant;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: emphasized
            ? colors.primaryContainer
            : colors.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(24),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ExcludeSemantics(child: Icon(icon, size: 14, color: foreground)),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: foreground,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class MobileHero extends StatelessWidget {
  const MobileHero({
    super.key,
    required this.title,
    this.description,
    required this.icon,
    required this.status,
    this.action,
  });
  final String title;
  final String? description;
  final IconData icon;
  final Widget status;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final illustration = ExcludeSemantics(
      child: SizedBox(
        width: 56,
        height: 56,
        child: CustomPaint(
          painter: _SignalPainter(colors.primary),
          child: Center(child: Icon(icon, size: 24, color: colors.primary)),
        ),
      ),
    );
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colors.primaryContainer.withValues(alpha: .42),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colors.primary.withValues(alpha: .12)),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide = constraints.maxWidth >= 600;
          final content = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (wide)
                status
              else
                Row(
                  children: [
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: status,
                      ),
                    ),
                    const SizedBox(width: 8),
                    illustration,
                  ],
                ),
              const SizedBox(height: 8),
              Text(
                title,
                style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  fontSize: 19,
                  color: colors.onSurface,
                ),
              ),
              if (description != null && description!.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  description!,
                  style: TextStyle(color: colors.onSurfaceVariant, height: 1.5),
                ),
              ],
              if (action != null) ...[
                const SizedBox(height: 12),
                SizedBox(width: wide ? 360 : double.infinity, child: action!),
              ],
            ],
          );
          return wide
              ? Row(
                  children: [
                    Expanded(child: content),
                    const SizedBox(width: 16),
                    illustration,
                  ],
                )
              : content;
        },
      ),
    );
  }
}

class _SignalPainter extends CustomPainter {
  _SignalPainter(this.color);
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 84, size.height / 84);
    const center = Offset(42, 42);
    final paint = Paint()
      ..color = color.withValues(alpha: .16)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    for (final radius in [25.0, 34.0, 41.0]) {
      canvas.drawCircle(center, radius, paint);
    }
    canvas.drawCircle(
      center,
      25,
      Paint()..color = color.withValues(alpha: .08),
    );
    for (final point in [
      const Offset(16, 20),
      const Offset(72, 58),
      const Offset(43, 1),
    ]) {
      canvas.drawCircle(
        point,
        3,
        Paint()..color = color.withValues(alpha: .65),
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_SignalPainter oldDelegate) => oldDelegate.color != color;
}

class MobileMetric extends StatelessWidget {
  const MobileMetric({
    super.key,
    required this.label,
    required this.value,
    required this.icon,
  });
  final String label;
  final String value;
  final IconData icon;
  @override
  Widget build(BuildContext context) => MobilePanel(
    padding: const EdgeInsets.all(10),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ExcludeSemantics(
          child: Icon(
            icon,
            size: 18,
            color: Theme.of(context).colorScheme.primary,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          value,
          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          style: TextStyle(
            fontSize: 12,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    ),
  );
}

class MobileMetrics extends StatelessWidget {
  const MobileMetrics({super.key, required this.children});
  final List<Widget> children;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final columns =
          MediaQuery.textScalerOf(context).scale(14) > 22 &&
              constraints.maxWidth < 400
          ? 1
          : constraints.maxWidth >= 600
          ? children.length.clamp(1, 4)
          : 2;
      return Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final child in children)
            SizedBox(
              width: (constraints.maxWidth - (columns - 1) * 8) / columns,
              child: child,
            ),
        ],
      );
    },
  );
}

class MobileEmptyState extends StatelessWidget {
  const MobileEmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.message,
  });
  final IconData icon;
  final String title;
  final String? message;
  @override
  Widget build(BuildContext context) => MobilePanel(
    child: Column(
      children: [
        const SizedBox(height: 4),
        MobileIconTile(icon, size: 44),
        const SizedBox(height: 10),
        Text(
          title,
          textAlign: TextAlign.center,
          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15),
        ),
        if (message != null && message!.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(
            message!,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              height: 1.5,
            ),
          ),
        ],
        const SizedBox(height: 4),
      ],
    ),
  );
}

class MobileNotice extends StatelessWidget {
  const MobileNotice(
    this.message, {
    super.key,
    this.error = false,
    this.icon = Icons.info_outline,
  });
  final String message;
  final bool error;
  final IconData icon;
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: error ? colors.errorContainer : colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ExcludeSemantics(
            child: Icon(
              error ? Icons.error_outline : icon,
              size: 18,
              color: error ? colors.onErrorContainer : colors.primary,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                fontSize: 13,
                height: 1.45,
                color: error
                    ? colors.onErrorContainer
                    : colors.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
