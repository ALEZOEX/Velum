// Provided by the pinned Flutter tool from --build-name or pubspec.yaml.
const _buildName = String.fromEnvironment(
  'FLUTTER_BUILD_NAME',
  defaultValue: 'dev',
);

// The Linux Flutter target takes its base version from pubspec.yaml. A
// manually selected Linux preview adds its build number to this name.
const _linuxPreview = int.fromEnvironment('VELUM_LINUX_PREVIEW');
const appVersion = _linuxPreview > 0
    ? '$_buildName-preview.$_linuxPreview'
    : _buildName;
