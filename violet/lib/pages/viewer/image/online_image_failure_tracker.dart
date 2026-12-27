/// Tracks only confirmed network image failures across lazily mounted pages.
///
/// A page whose image is still loading or whose URL is not yet available is
/// not eligible for the purple "retry failed images" action.
class OnlineImageFailureTracker {
  final Set<int> _failed = <int>{};

  void markFailed(int index) {
    if (index >= 0) _failed.add(index);
  }

  void markLoading(int index) {
    _failed.remove(index);
  }

  void markLoaded(int index) {
    _failed.remove(index);
  }

  bool isFailed(int index) => _failed.contains(index);

  List<int> retryablePages({
    required int pageCount,
    required bool Function(int index) hasUrl,
    int? priorityIndex,
  }) {
    final pages = [
      for (var index = 0; index < pageCount; index++)
        if (isFailed(index) && hasUrl(index)) index,
    ];
    if (priorityIndex == null || pages.length <= 1) return pages;

    pages.sort((left, right) {
      final leftDistance = (left - priorityIndex).abs();
      final rightDistance = (right - priorityIndex).abs();
      if (leftDistance != rightDistance) {
        return leftDistance.compareTo(rightDistance);
      }
      // Prefer the upcoming page ahead of the reader over an equidistant earlier page.
      final leftAhead = left >= priorityIndex ? 0 : 1;
      final rightAhead = right >= priorityIndex ? 0 : 1;
      if (leftAhead != rightAhead) return leftAhead.compareTo(rightAhead);
      return left.compareTo(right);
    });
    return pages;
  }
}
