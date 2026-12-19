import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plai/services/app_update/app_update_service.dart';

List<int> _integer(int value) {
  var remaining = value.abs();
  final bytes = List<int>.generate(8, (_) {
    final next = remaining & 255;
    remaining >>= 8;
    return next;
  });
  if (value < 0) bytes[7] |= 128;
  return bytes;
}

void main() {
  late Directory temp;
  late File base;
  late List<int> original;
  late List<int> target;
  late List<int> patch;
  late Map<String, Object?> manifest;
  late List<String> requests;
  late List<AppUpdateProgress> progress;
  late AppUpdateService service;
  var patchStatus = 200;
  var baseLoads = 0;
  var baseUnavailable = false;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('plai_delta_flow_');
    original = List.filled(2 * 1024 * 1024, 65);
    target = [...original, 66, 67, 68];
    base = File('${temp.path}/installed.apk');
    await base.writeAsBytes(original);
    final control = gzip.encode([
      ..._integer(original.length),
      ..._integer(3),
      ..._integer(0),
    ]);
    final diff = gzip.encode(List.filled(original.length, 0));
    final extra = gzip.encode([66, 67, 68]);
    patch = [
      ...ascii.encode('PLDIFF01'),
      ..._integer(control.length),
      ..._integer(diff.length),
      ..._integer(target.length),
      ...control,
      ...diff,
      ...extra,
    ];
    manifest = {
      'schemaVersion': 1,
      'version': '2.4.2',
      'assets': {
        'android': {
          'name': 'new.apk',
          'path': 'releases/2.4.2/new.apk',
          'size': target.length,
          'sha256': sha256.convert(target).toString(),
          'delta': {
            'format': AppUpdateDelta.format,
            'fromVersion': '2.4.1',
            'fromSize': original.length,
            'fromSha256': sha256.convert(original).toString(),
            'name': 'update.patch',
            'path': 'releases/2.4.2/update.patch',
            'size': patch.length,
            'sha256': sha256.convert(patch).toString(),
          },
        },
      },
    };
    patchStatus = 200;
    baseLoads = 0;
    baseUnavailable = false;
    requests = [];
    progress = [];
    service = AppUpdateService(
      config: const AppUpdateConfig(origin: 'https://updates.example.com'),
      platform: AppUpdatePlatform.android,
      versionLoader: () async => '2.4.1',
      downloadDirectoryLoader: () async => Directory('${temp.path}/updates'),
      baseApkLoader: () async {
        baseLoads++;
        return baseUnavailable ? null : base;
      },
      client: MockClient((request) async {
        requests.add(request.url.path);
        if (request.url.path.endsWith('latest.json')) {
          return http.Response(jsonEncode(manifest), 200);
        }
        if (request.url.path.endsWith('.patch')) {
          return http.Response.bytes(patch, patchStatus);
        }
        return http.Response.bytes(target, 200);
      }),
    );
  });
  tearDown(() async {
    service.dispose();
    await temp.delete(recursive: true);
  });

  Map<String, Object?> asset() =>
      ((manifest['assets'] as Map)['android'] as Map).cast();
  Map<String, Object?> delta() => (asset()['delta'] as Map).cast();

  void useClient(
    http.Client client, {
    Duration idle = const Duration(seconds: 30),
  }) {
    service.dispose();
    service = AppUpdateService(
      client: client,
      config: const AppUpdateConfig(origin: 'https://updates.example.com'),
      platform: AppUpdatePlatform.android,
      versionLoader: () async => '2.4.1',
      downloadDirectoryLoader: () async => Directory('${temp.path}/updates'),
      baseApkLoader: () async => base,
      downloadIdleTimeout: idle,
    );
  }

  Future<File> download() async {
    final check = await service.checkForUpdate();
    expect(check.status, AppUpdateCheckStatus.updateAvailable);
    return service.download(check.candidate!, onProgress: progress.add);
  }

  test('精确基线下载补丁并真实合成，仅完整目标哈希通过才返回APK', () async {
    final result = await download();
    expect(await result.readAsBytes(), target);
    expect(await base.readAsBytes(), original);
    expect(requests.where((r) => r.endsWith('.apk')), isEmpty);
    expect(requests.where((r) => r.endsWith('.patch')), hasLength(1));
    expect(progress.any((p) => p.isDelta), isTrue);
    expect(progress.any((p) => p.phase == AppUpdatePhase.applying), isTrue);
    expect(progress.any((p) => p.phase == AppUpdatePhase.verifying), isTrue);
    expect(
      await Directory('${temp.path}/updates')
          .list()
          .map((e) => e.path)
          .toList(),
      [result.path],
    );
  });

  test('补丁链每次合成下一版本，安装后继续直到最新', () async {
    final List<int> intermediate = List<int>.filled(original.length, 66);
    asset()['name'] = 'Plai-android-2.4.2.apk';
    asset()['path'] = 'releases/2.4.2/Plai-android-2.4.2.apk';
    delta()['fromVersion'] = '2.4.0';
    delta()['fromSha256'] = sha256.convert(original).toString();
    delta()['fromSize'] = original.length;
    delta()['name'] = 'Plai-android-2.4.0-to-2.4.2.patch';
    delta()['path'] = 'releases/2.4.2/Plai-android-2.4.0-to-2.4.2.patch';
    final List<int> firstControl = gzip.encode(<int>[
      ..._integer(original.length),
      ..._integer(0),
      ..._integer(0),
    ]);
    final List<int> firstDiff = gzip.encode(
      List<int>.filled(original.length, 1),
    );
    final List<int> firstPatch = <int>[
      ...ascii.encode('PLDIFF01'),
      ..._integer(firstControl.length),
      ..._integer(firstDiff.length),
      ..._integer(intermediate.length),
      ...firstControl,
      ...firstDiff,
      ...gzip.encode(<int>[]),
    ];
    final List<int> secondControl = gzip.encode(<int>[
      ..._integer(intermediate.length),
      ..._integer(3),
      ..._integer(0),
    ]);
    final List<int> secondDiff = gzip.encode(
      List<int>.filled(intermediate.length, 255),
    );
    final List<int> secondPatch = <int>[
      ...ascii.encode('PLDIFF01'),
      ..._integer(secondControl.length),
      ..._integer(secondDiff.length),
      ..._integer(target.length),
      ...secondControl,
      ...secondDiff,
      ...gzip.encode(<int>[66, 67, 68]),
    ];
    final Map<String, Object?> intermediateAsset = <String, Object?>{
      'name': 'Plai-android-2.4.1.apk',
      'path': 'releases/2.4.1/Plai-android-2.4.1.apk',
      'size': intermediate.length,
      'sha256': sha256.convert(intermediate).toString(),
    };
    Map<String, Object?> step({
      required String fromVersion,
      required String toVersion,
      required List<int> fromBytes,
      required Map<String, Object?> targetAsset,
      required String patchName,
      required String patchPath,
      required List<int> patchBytes,
    }) => <String, Object?>{
      'format': AppUpdateDelta.format,
      'fromVersion': fromVersion,
      'fromSha256': sha256.convert(fromBytes).toString(),
      'fromSize': fromBytes.length,
      'toVersion': toVersion,
      'targetAsset': targetAsset,
      'notes': 'Update to $toVersion',
      'announcement': '',
      'name': patchName,
      'path': patchPath,
      'size': patchBytes.length,
      'sha256': sha256.convert(patchBytes).toString(),
    };
    asset()['deltaChain'] = <Map<String, Object?>>[
      step(
        fromVersion: '2.4.0',
        toVersion: '2.4.1',
        fromBytes: original,
        targetAsset: intermediateAsset,
        patchName: 'Plai-android-2.4.0-to-2.4.1.patch',
        patchPath: 'releases/2.4.1/Plai-android-2.4.0-to-2.4.1.patch',
        patchBytes: firstPatch,
      ),
      step(
        fromVersion: '2.4.1',
        toVersion: '2.4.2',
        fromBytes: intermediate,
        targetAsset: <String, Object?>{
          'name': asset()['name'],
          'path': asset()['path'],
          'size': asset()['size'],
          'sha256': asset()['sha256'],
        },
        patchName: 'Plai-android-2.4.1-to-2.4.2.patch',
        patchPath: 'releases/2.4.2/Plai-android-2.4.1-to-2.4.2.patch',
        patchBytes: secondPatch,
      ),
    ];
    await base.writeAsBytes(original);
    var installedVersion = '2.4.0';
    service.dispose();
    service = AppUpdateService(
      config: const AppUpdateConfig(origin: 'https://updates.example.com'),
      platform: AppUpdatePlatform.android,
      versionLoader: () async => installedVersion,
      downloadDirectoryLoader: () async => Directory('${temp.path}/updates'),
      baseApkLoader: () async => base,
      client: MockClient((request) async {
        requests.add(request.url.path);
        if (request.url.path.endsWith('latest.json')) {
          return http.Response(jsonEncode(manifest), 200);
        }
        if (request.url.path.endsWith('2.4.0-to-2.4.1.patch')) {
          return http.Response.bytes(firstPatch, 200);
        }
        if (request.url.path.endsWith('.patch')) {
          return http.Response.bytes(secondPatch, 200);
        }
        return http.Response.bytes(target, 200);
      }),
    );

    final check = await service.checkForUpdate();
    expect(
      check.status,
      AppUpdateCheckStatus.updateAvailable,
      reason: check.message,
    );
    final candidate = check.candidate!;
    expect(candidate.currentVersion, '2.4.0');
    expect(candidate.version, '2.4.1');
    expect(candidate.asset!.path, intermediateAsset['path']);
    expect(candidate.delta!.asset.name, 'Plai-android-2.4.0-to-2.4.1.patch');
    expect(candidate.notes, 'Update to 2.4.1');
    final File downloaded = await service.download(candidate);
    expect(await downloaded.readAsBytes(), intermediate);
    expect(requests.where((path) => path.endsWith('.patch')), hasLength(1));
    expect(requests.where((path) => path.endsWith('.apk')), isEmpty);

    installedVersion = '2.4.1';
    await base.writeAsBytes(intermediate);
    requests.clear();
    final next = (await service.checkForUpdate()).candidate!;
    expect(next.currentVersion, '2.4.1');
    expect(next.version, '2.4.2');
    expect(next.delta!.asset.name, 'Plai-android-2.4.1-to-2.4.2.patch');
    expect(await (await service.download(next)).readAsBytes(), target);
    expect(requests.where((path) => path.endsWith('.patch')), hasLength(1));
    expect(requests.where((path) => path.endsWith('.apk')), isEmpty);

    installedVersion = '2.4.2';
    final latest = await service.checkForUpdate();
    expect(latest.status, AppUpdateCheckStatus.upToDate);
    expect(latest.candidate, isNull);
  });

  test('补丁链存在断点时提示手动安装', () async {
    asset()['deltaChain'] = <Map<String, Object?>>[
      <String, Object?>{
        'format': AppUpdateDelta.format,
        'fromVersion': '2.4.0',
        'fromSha256': sha256.convert(original).toString(),
        'fromSize': original.length,
        'toVersion': '2.4.1',
        'targetAsset': <String, Object?>{
          'name': 'Plai-android-2.4.1.apk',
          'path': 'releases/2.4.1/Plai-android-2.4.1.apk',
          'size': original.length,
          'sha256': sha256.convert(original).toString(),
        },
        'name': 'Plai-android-2.4.0-to-2.4.1.patch',
        'path': 'releases/2.4.1/Plai-android-2.4.0-to-2.4.1.patch',
        'size': patch.length,
        'sha256': sha256.convert(patch).toString(),
      },
    ];
    service.dispose();
    service = AppUpdateService(
      config: const AppUpdateConfig(origin: 'https://updates.example.com'),
      platform: AppUpdatePlatform.android,
      versionLoader: () async => '2.4.0',
      downloadDirectoryLoader: () async => Directory('${temp.path}/updates'),
      baseApkLoader: () async => base,
      client: MockClient((request) async {
        requests.add(request.url.path);
        if (request.url.path.endsWith('latest.json')) {
          return http.Response(jsonEncode(manifest), 200);
        }
        if (request.url.path.endsWith('.patch')) {
          return http.Response.bytes(patch, 200);
        }
        return http.Response.bytes(target, 200);
      }),
    );
    final AppUpdateCheckResult check = await service.checkForUpdate();
    expect(check.candidate!.version, '2.4.2');
    expect(check.candidate!.delta, isNull);
    expect(check.candidate!.requiresManualInstall, isTrue);
    await expectLater(
      service.download(check.candidate!),
      throwsA(isA<AppUpdateException>()),
    );
    expect(requests.where((path) => path.endsWith('.apk')), isEmpty);
    expect(requests.where((path) => path.endsWith('.patch')), isEmpty);
  });

  Future<void> expectManualInstallFailure(Future<File> operation) async {
    await expectLater(
      operation,
      throwsA(
        isA<AppUpdateException>().having(
          (error) => error.message,
          'message',
          contains('手动安装'),
        ),
      ),
    );
    expect(requests.where((r) => r.endsWith('.apk')), isEmpty);
  }

  test('版本号相同但APK字节不同，停止并引导手动安装', () async {
    await base.writeAsBytes(List.filled(original.length, 70));
    await expectManualInstallFailure(download());
    expect(requests.where((r) => r.endsWith('.patch')), isEmpty);
  });

  test('分包或本机旧APK不可用，引导手动安装', () async {
    baseUnavailable = true;
    await expectManualInstallFailure(download());
    expect(requests.where((r) => r.endsWith('.patch')), isEmpty);
  });

  test('补丁404时停止并引导手动安装', () async {
    patchStatus = 404;
    await expectManualInstallFailure(download());
    expect(requests.where((r) => r.endsWith('.patch')), hasLength(1));
  });

  test('补丁下载哈希不一致，引导手动安装', () async {
    patch = [...patch]..[0] ^= 1;
    await expectManualInstallFailure(download());
  });

  test('补丁文件格式损坏时引导手动安装并清理合成文件', () async {
    patch = [...patch]..[0] ^= 1;
    delta()['sha256'] = sha256.convert(patch).toString();
    await expectManualInstallFailure(download());
    expect(
      await Directory('${temp.path}/updates')
          .list()
          .map((e) => e.path)
          .toList(),
      isEmpty,
    );
  });

  test('合成结果大小相同但最终APK哈希不符，停止并引导手动安装', () async {
    final oldHash = asset()['sha256'];
    target[target.length - 1] = 69;
    asset()['sha256'] = sha256.convert(target).toString();
    expect(asset()['sha256'], isNot(oldHash));
    await expectManualInstallFailure(download());
  });

  for (final invalid in [
    ('format', 'future-format'),
    ('fromVersion', '2.4.0'),
    ('fromSha256', 'bad'),
    ('fromSize', -1),
    ('path', 'releases/2.4.2/../bad.patch'),
    ('path', 'releases/2.4.0/update.patch'),
    ('name', '../bad.patch'),
    ('size', 2 * 1024 * 1024),
  ]) {
    test('delta非法或不适配时引导手动安装 $invalid', () async {
      delta()[invalid.$1] = invalid.$2;
      final check = await service.checkForUpdate();
      expect(check.status, AppUpdateCheckStatus.updateAvailable);
      expect(check.candidate!.delta, isNull);
      expect(check.candidate!.requiresManualInstall, isTrue);
      await expectManualInstallFailure(service.download(check.candidate!));
      expect(baseLoads, 0);
      expect(requests.where((r) => r.endsWith('.patch')), isEmpty);
    });
  }

  test('旧版清单无delta时引导手动安装', () async {
    asset().remove('delta');
    await expectManualInstallFailure(download());
    expect(baseLoads, 0);
  });

  test('已缓存完整目标APK时不再合成或下载', () async {
    final first = await download();
    requests.clear();
    baseLoads = 0;
    final second = await download();
    expect(second.path, first.path);
    expect(requests, ['/downloads/plai/latest.json']);
    expect(baseLoads, 0);
  });

  for (final acceptsRange in [true, false]) {
    test('补丁下载保留断点续传，服务器支持Range=$acceptsRange', () async {
      final candidate = (await service.checkForUpdate()).candidate!;
      final dir = Directory('${temp.path}/updates');
      await dir.create();
      const offset = 32;
      await File('${dir.path}/2.4.2-${delta()['sha256']}.part')
          .writeAsBytes(patch.sublist(0, offset));
      final ranges = <String?>[];
      useClient(
        MockClient((request) async {
          expect(request.url.path.endsWith('.patch'), isTrue);
          ranges.add(request.headers['range']);
          if (acceptsRange && ranges.length == 1) {
            return http.Response.bytes(
              patch.sublist(offset),
              206,
              headers: {
                'content-range':
                    'bytes $offset-${patch.length - 1}/${patch.length}',
              },
            );
          }
          return http.Response.bytes(patch, 200);
        }),
      );
      final result = await service.download(candidate);
      expect(await result.readAsBytes(), target);
      expect(
        ranges,
        acceptsRange ? ['bytes=$offset-'] : ['bytes=$offset-', null],
      );
    });
  }

  test('补丁下载停滞时引导手动安装并清理补丁半包', () async {
    final candidate = (await service.checkForUpdate()).candidate!;
    final stalled = StreamController<List<int>>();
    stalled.add(patch.sublist(0, 32));
    addTearDown(stalled.close);
    useClient(
      MockClient.streaming((request, _) async {
        requests.add(request.url.path);
        return request.url.path.endsWith('.patch')
            ? http.StreamedResponse(stalled.stream, 200)
            : http.StreamedResponse(Stream.value(target), 200);
      }),
      idle: const Duration(milliseconds: 50),
    );
    await expectManualInstallFailure(
      service.download(candidate, onProgress: progress.add),
    );
    expect(
      await Directory('${temp.path}/updates')
          .list()
          .map((e) => e.path)
          .toList(),
      isEmpty,
    );
  });

  test('崩溃后留下完整part时先校验复用，不再请求bytes=size-导致416', () async {
    final dir = Directory('${temp.path}/updates');
    await dir.create();
    await File('${dir.path}/2.4.2-${asset()['sha256']}.part')
        .writeAsBytes(target);
    final result = await download();
    expect(await result.readAsBytes(), target);
    expect(requests, ['/downloads/plai/latest.json']);
    expect(baseLoads, 0);
  });

  test('补丁part长度正确但哈希错误时清理后从头下载', () async {
    final candidate = (await service.checkForUpdate()).candidate!;
    final dir = Directory('${temp.path}/updates');
    await dir.create();
    await File('${dir.path}/2.4.2-${delta()['sha256']}.part')
        .writeAsBytes(List.filled(patch.length, 90));
    useClient(
      MockClient((request) async {
        expect(request.url.path.endsWith('.patch'), isTrue);
        expect(request.headers['range'], isNull);
        return http.Response.bytes(patch, 200);
      }),
    );
    expect(await (await service.download(candidate)).readAsBytes(), target);
  });

  test('补丁服务器失败时停止并清理，不返回未经验证的安装包', () async {
    final candidate = (await service.checkForUpdate()).candidate!;
    useClient(
      MockClient((request) async {
        requests.add(request.url.path);
        return http.Response('failed', 503);
      }),
    );
    await expectLater(
      service.download(candidate),
      throwsA(isA<AppUpdateException>()),
    );
    expect(requests.where((r) => r.endsWith('.patch')), hasLength(1));
    expect(requests.where((r) => r.endsWith('.apk')), isEmpty);
    expect(await Directory('${temp.path}/updates').list().toList(), isEmpty);
  });
}
