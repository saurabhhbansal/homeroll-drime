import 'package:immich_mobile/drime/drime_oauth.dart';

class MemoryStore implements DrimeTokenStore {
  DrimeTokens? tokens;

  MemoryStore([this.tokens]);

  @override
  Future<DrimeTokens?> read() async => tokens;

  @override
  Future<void> write(DrimeTokens? tokens) async => this.tokens = tokens;
}
