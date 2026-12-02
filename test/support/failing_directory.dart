import 'dart:io';

/// Real filesystem operations except the selected deletion failure.
class FailingDirectory implements Directory {
  FailingDirectory(this.delegate, this.failDelete);
  final Directory delegate;
  final bool Function(String) failDelete;
  @override
  String get path => delegate.path;
  @override
  Future<FileStat> stat() => delegate.stat();
  @override
  FileStat statSync() => delegate.statSync();
  @override
  Directory get parent => FailingDirectory(delegate.parent, failDelete);
  @override
  Uri get uri => delegate.uri;
  @override
  Future<String> resolveSymbolicLinks() => delegate.resolveSymbolicLinks();
  @override
  Directory get absolute => FailingDirectory(delegate.absolute, failDelete);
  @override
  Future<Directory> create({bool recursive = false}) async {
    await delegate.create(recursive: recursive);
    return this;
  }

  @override
  Future<Directory> createTemp([String? prefix]) async =>
      FailingDirectory(await delegate.createTemp(prefix), failDelete);
  @override
  Stream<FileSystemEntity> list(
          {bool recursive = false, bool followLinks = true}) =>
      delegate.list(recursive: recursive, followLinks: followLinks).map(
          (entry) =>
              entry is Directory ? FailingDirectory(entry, failDelete) : entry);
  @override
  Future<Directory> delete({bool recursive = false}) async {
    if (failDelete(path)) {
      throw FileSystemException('simulated delete failure', path);
    }
    await delegate.delete(recursive: recursive);
    return this;
  }

  @override
  Future<bool> exists() => delegate.exists();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
