import 'dart:io';

import 'package:crypto/crypto.dart';

/// Copy and hash in one bounded stream, then independently verify the stored
/// bytes and re-read the source to reject concurrent source modifications.
Future<Digest> copyVerifiedFile(
    File source, File target, int expectedBytes) async {
  final digestResult = _DigestResult();
  final hashing = sha256.startChunkedConversion(digestResult);
  final output = await target.open(mode: FileMode.write);
  var bytes = 0;
  try {
    await for (final chunk in source.openRead()) {
      bytes += chunk.length;
      if (bytes > expectedBytes) {
        throw const FileSystemException('复制期间原文件长度发生变化');
      }
      hashing.add(chunk);
      await output.writeFrom(chunk);
    }
    await output.flush();
  } finally {
    hashing.close();
    await output.close();
  }
  if (bytes != expectedBytes) {
    throw const FileSystemException('原文件长度与资源信息不符');
  }
  final copied = await sha256.bind(target.openRead()).first;
  final after = await sha256.bind(source.openRead()).first;
  if (copied != digestResult.value ||
      copied != after ||
      await target.length() != expectedBytes) {
    throw const FileSystemException('文件复制校验失败');
  }
  return copied;
}

class _DigestResult implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}
