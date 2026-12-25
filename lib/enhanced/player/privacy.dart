/// Keep non-public media in the original in-app native player.
bool isPrivateMediaUri(String value) {
  final uri = Uri.tryParse(value);
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
    return true;
  }
  final host = uri.host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
  return host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      host == 'localhost' ||
      host.endsWith('.localhost') ||
      host == '::1' ||
      host == '0:0:0:0:0:0:0:1' ||
      host == '::' ||
      host.startsWith('::ffff:') ||
      host.startsWith('127.') ||
      host.startsWith('0.') ||
      host == '127' ||
      host == '2130706433' ||
      host.startsWith('0x');
}
