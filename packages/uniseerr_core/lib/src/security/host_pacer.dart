/// Space request starts per hostname without holding a slot during I/O.
final class HostPacer {
  HostPacer({this.spacing = const Duration(milliseconds: 50)});
  static final shared = HostPacer();
  final Duration spacing;
  final _tails = <String, Future<void>>{};

  Future<void> wait(Uri url) async {
    final host = url.host;
    final turn = _tails[host] ?? Future<void>.value();
    final next = turn.then((_) => Future<void>.delayed(spacing));
    _tails[host] = next;
    next.whenComplete(() {
      if (identical(_tails[host], next)) _tails.remove(host);
    }).ignore();
    await turn;
  }
}
