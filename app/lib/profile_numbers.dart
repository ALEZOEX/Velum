import 'models.dart';
import 'profile_title.dart';

/// Compare what users see, including profiles with redacted names.
/// Positions always refer to the full list before sorting or filtering.
Map<Profile, int> duplicateProfileNumbers(List<Profile> profiles) {
  final seen = <String>{};
  final repeated = <String>{};
  for (final profile in profiles) {
    final title = safeProfileTitle(profile);
    if (!seen.add(title)) repeated.add(title);
  }
  return {
    for (final (index, p) in profiles.indexed)
      if (repeated.contains(safeProfileTitle(p))) p: index + 1,
  };
}

String numberedProfileTitle(Profile profile, Map<Profile, int> numbers) {
  final title = safeProfileTitle(profile);
  final number = numbers[profile];
  return number == null ? title : '№$number $title';
}
