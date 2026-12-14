import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:equatable/equatable.dart';

import '../models/user.dart';
import '../models/account.dart';
import '../services/kikoeru_api_service.dart';
import '../services/storage_service.dart';
import '../services/account_database.dart';
import '../services/log_service.dart';
import '../utils/server_utils.dart';

final _log = LogService.instance;

// Kikoeru API Service Provider
final kikoeruApiServiceProvider = Provider<KikoeruApiService>((ref) {
  return KikoeruApiService();
});

// Auth state
class AuthState extends Equatable {
  final User? currentUser;
  final String? token;
  final String? host;
  final bool isLoading;
  final String? error;
  final bool isLoggedIn;

  const AuthState({
    this.currentUser,
    this.token,
    this.host,
    this.isLoading = false,
    this.error,
    this.isLoggedIn = false,
  });

  AuthState copyWith({
    User? currentUser,
    String? token,
    String? host,
    bool? isLoading,
    String? error,
    bool? isLoggedIn,
  }) {
    return AuthState(
      currentUser: currentUser ?? this.currentUser,
      token: token ?? this.token,
      host: host ?? this.host,
      isLoading: isLoading ?? this.isLoading,
      error: error,
      isLoggedIn: isLoggedIn ?? this.isLoggedIn,
    );
  }

  @override
  List<Object?> get props => [
    currentUser,
    token,
    host,
    isLoading,
    error,
    isLoggedIn,
  ];
}

// Auth notifier
class AuthNotifier extends StateNotifier<AuthState> {
  final KikoeruApiService _apiService;

  AuthNotifier(this._apiService) : super(const AuthState()) {
    _loadCurrentUser();
  }

  int _generation = 0;
  Future<void> _writing = Future.value();

  // 网络验证可并行，只有最终发布会话、退出和切换账号需按顺序写入。
  Future<T> _publish<T>(Future<T> Function() action) {
    final next = _writing.then((_) => action());
    _writing = next.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return next;
  }

  Future<void> _loadCurrentUser() async {
    final generation = ++_generation;
    if (generation > 1) await _writing;
    if (!mounted || generation != _generation) return;
    try {
      _log.captureOutput('[Auth] Loading current user...');

      // First try to load from storage (faster)
      final token = StorageService.getString('auth_token');
      final host = StorageService.getString('server_host');
      final userJson = StorageService.getMap('current_user');

      _log.captureOutput(
        '[Auth] Stored token: ${token != null ? "exists" : "null"}',
      );
      _log.captureOutput('[Auth] Stored host: $host');

      if (token != null && host != null) {
        _apiService.init(token, host);

        User? user;
        if (userJson != null) {
          user = User.fromJson(userJson);
          _log.captureOutput('[Auth] Loaded user from storage: ${user.name}');
        }

        state = state.copyWith(
          token: token,
          host: host,
          currentUser: user,
          isLoggedIn: true,
        );

        // Validate token by fetching user info
        try {
          _log.captureOutput('[Auth] Validating token...');
          await _refreshUserInfo(generation);
          _log.captureOutput(
            '[Auth] Token is valid, user logged in successfully',
          );
          return; // Token is valid, we're done
        } catch (e) {
          _log.captureOutput('[Auth] Token validation failed: $e');
          // Token is invalid, try to re-login with saved account
        }
      }

      if (!mounted || generation != _generation) return;
      // If no valid token, try to load from database and re-login
      _log.captureOutput('[Auth] Checking database for active account...');
      final activeAccount = await AccountDatabase.instance.getActiveAccount();
      if (!mounted || generation != _generation) return;

      if (activeAccount != null) {
        // Silently re-login with saved credentials
        _log.captureOutput(
          '[Auth] Found active account in database: ${activeAccount.username}',
        );
        _log.captureOutput('[Auth] Re-logging in with saved account...');

        final success = await _authenticate(
          generation,
          activeAccount.username,
          activeAccount.password,
          activeAccount.host,
          activeAccount.serverCookie,
          silent: true, // Don't show loading state
        );

        if (!mounted || generation != _generation) return;
        if (success) {
          _log.captureOutput('[Auth] Re-login successful');
          return;
        } else {
          _log.captureOutput(
            '[Auth] Re-login failed due to network or server issue',
          );
          // 网络问题导致登录失败，但我们有缓存的账户信息
          // 允许用户以离线模式进入应用（可以使用本地下载内容）
          _log.captureOutput(
            '[Auth] Entering offline mode with cached account',
          );

          // 使用缓存的账户信息设置基本状态
          _apiService.init('', activeAccount.host);

          state = state.copyWith(
            currentUser: User(
              name: activeAccount.username,
              group: 'guest',
              loggedIn: false, // 标记为未完全登录（离线模式）
              host: activeAccount.host,
              password: activeAccount.password,
              token: '',
              lastUpdateTime: DateTime.now(),
            ),
            host: activeAccount.host,
            token: '',
            isLoggedIn: false, // 离线模式
            error: '网络连接失败，以离线模式启动',
          );

          _log.captureOutput('[Auth] Offline mode activated');
          return;
        }
      } else {
        _log.captureOutput('[Auth] No active account found in database');
      }

      // If all fails, logout
      _log.captureOutput('[Auth] No valid authentication found, logging out');
      if (mounted && generation == _generation) await logout();
    } catch (e) {
      _log.captureOutput('[Auth] Failed to load saved auth: $e');

      // 在异常情况下，也尝试检查是否有缓存账户
      try {
        final activeAccount = await AccountDatabase.instance.getActiveAccount();
        if (!mounted || generation != _generation) return;
        if (activeAccount != null) {
          _log.captureOutput(
            '[Auth] Exception occurred but found cached account, entering offline mode',
          );

          _apiService.init('', activeAccount.host);

          state = state.copyWith(
            currentUser: User(
              name: activeAccount.username,
              group: 'guest',
              loggedIn: false,
              host: activeAccount.host,
              password: activeAccount.password,
              token: '',
              lastUpdateTime: DateTime.now(),
            ),
            host: activeAccount.host,
            token: '',
            isLoggedIn: false,
            error: '网络连接失败，以离线模式启动',
          );

          return;
        }
      } catch (dbError) {
        _log.captureOutput('[Auth] Failed to check database: $dbError');
      }

      if (mounted && generation == _generation) await logout();
    }
  }

  Future<bool> login(
    String username,
    String password,
    String host,
    String? serverCookie, {
    bool silent = false,
    int? accountId,
  }) => _authenticate(
    ++_generation,
    username,
    password,
    host,
    serverCookie,
    silent: silent,
    accountId: accountId,
  );

  Future<bool> register(
    String username,
    String password,
    String host, [
    String? serverCookie,
  ]) => _authenticate(
    ++_generation,
    username,
    password,
    host,
    serverCookie,
    register: true,
  );

  Future<bool> _authenticate(
    int generation,
    String username,
    String password,
    String host,
    String? serverCookie, {
    bool silent = false,
    bool register = false,
    int? accountId,
  }) async {
    if (!silent) state = state.copyWith(isLoading: true);
    final candidate = _apiService.forAuthentication(serverCookie);
    try {
      if (host.endsWith('/')) host = host.substring(0, host.length - 1);
      candidate.init('', host);
      final response = register
          ? await candidate.register(username, password, host)
          : await candidate.login(username, password, host);
      if (!mounted || generation != _generation) return false;
      final token = response['token'] as String?;
      if (token == null || token.isEmpty) throw StateError('No token received');
      final normalizedHost = candidate.currentHost!;
      candidate.init(token, normalizedHost);
      final user = User.fromJson(
        response['user'] != null ? response : await candidate.getUserInfo(),
      );
      if (ServerUtils.isOfficialServer(normalizedHost) && !user.loggedIn) {
        throw StateError('User not logged in');
      }
      final now = DateTime.now();
      final authenticatedUser = user.copyWith(
        password: password,
        host: normalizedHost,
        token: token,
        serverCookie: serverCookie,
        lastUpdateTime: now,
      );
      return await _publish(() async {
        if (!mounted || generation != _generation) return false;
        final fields = <String, String?>{
          'server_host': normalizedHost,
          'current_user': jsonEncode(authenticatedUser.toJson()),
          'server_cookie': serverCookie?.isNotEmpty == true
              ? serverCookie
              : null,
          'auth_token': token,
        };
        final previous = {
          for (final key in fields.keys) key: StorageService.getString(key),
        };
        try {
          for (final field in fields.entries) {
            await StorageService.saveStringChecked(field.key, field.value);
          }
          // 选择已保存账号时由同一个事务切换活动记录，页面不再二次写入。
          if (accountId != null) {
            await AccountDatabase.instance.setActiveAccount(accountId);
          } else {
            try {
              final accounts = await AccountDatabase.instance.getAllAccounts();
              final old = accounts
                  .where(
                    (account) =>
                        account.username == username &&
                        account.host == normalizedHost,
                  )
                  .firstOrNull;
              final account = Account(
                id: old?.id,
                username: username,
                password: password,
                host: normalizedHost,
                serverCookie: serverCookie,
                isActive: true,
                createdAt: old?.createdAt ?? now,
                lastUsedAt: now,
              );
              if (old == null) {
                await AccountDatabase.instance.createAccount(account);
              } else {
                await AccountDatabase.instance.updateAccount(account);
              }
            } catch (e) {
              // 首次登录仍可使用已保存的会话，沿用账号库不可用时的行为。
              _log.captureOutput(
                '[Auth] Failed to save account to database: $e',
              );
            }
          }
        } catch (_) {
          for (final field in previous.entries) {
            if (StorageService.getString(field.key) != field.value) {
              await StorageService.saveStringChecked(field.key, field.value);
            }
          }
          rethrow;
        }
        _apiService.init(token, normalizedHost);
        if (!mounted) return false;
        state = AuthState(
          currentUser: authenticatedUser,
          token: token,
          host: normalizedHost,
          isLoggedIn: true,
          isLoading: generation != _generation && state.isLoading,
        );
        return generation == _generation;
      });
    } catch (e) {
      if (!mounted || generation != _generation || silent) return false;
      String errorMessage = register
          ? 'Registration failed: $e'
          : 'Login failed: $e';

      if (register &&
          e is KikoeruApiException &&
          e.originalError is DioException) {
        final dioError = e.originalError as DioException;
        if (dioError.response != null && dioError.response?.statusCode == 403) {
          final data = dioError.response?.data;
          if (data is Map && data['error'] != null) {
            errorMessage = data['error'];
          } else if (data is String) {
            try {
              final json = jsonDecode(data);
              if (json is Map && json['error'] != null) {
                errorMessage = json['error'];
              }
            } catch (_) {
              // Ignore json decode error
            }
          }
        }
      }

      state = state.copyWith(isLoading: false, error: errorMessage);
      return false;
    } finally {
      candidate.dispose();
    }
  }

  Future<void> _refreshUserInfo(int generation) async {
    try {
      final userInfo = await _apiService.getUserInfo();
      final user = User.fromJson(userInfo);

      // For official servers, verify the loggedIn field
      // For self-hosted servers, skip this check as they may not return this field
      if (ServerUtils.isOfficialServer(state.host) && !user.loggedIn) {
        throw Exception('User not logged in');
      }

      await _publish(() async {
        if (!mounted || generation != _generation) return;
        await StorageService.setMap('current_user', user.toJson());
        if (mounted && generation == _generation) {
          state = state.copyWith(currentUser: user);
        }
      });
    } catch (e) {
      _log.captureOutput('Failed to refresh user info: $e');
      // Rethrow the exception so caller can handle it
      rethrow;
    }
  }

  Future<void> updateHost(String host) {
    ++_generation;
    return _publish(() => _updateHost(host));
  }

  Future<void> _updateHost(String host) async {
    if (state.token != null) {
      // Normalize host URL to include protocol
      String normalizedHost;
      if (host.startsWith('http://') || host.startsWith('https://')) {
        normalizedHost = host;
      } else {
        // For remote hosts, use HTTPS; for localhost, use HTTP
        if (host.contains('localhost') ||
            host.startsWith('127.0.0.1') ||
            host.startsWith('192.168.')) {
          normalizedHost = 'http://$host';
        } else {
          normalizedHost = 'https://$host';
        }
      }

      // 更新host时同步serverCookie配置
      final cookie = state.currentUser?.serverCookie;
      if (cookie != null && cookie.isNotEmpty) {
        await StorageService.setString('server_cookie', cookie);
      } else {
        await StorageService.remove('server_cookie');
      }

      _apiService.init(state.token!, normalizedHost);
      await StorageService.setString('server_host', normalizedHost);
      state = state.copyWith(host: normalizedHost, isLoading: false);
    }
  }

  Future<void> logout() {
    ++_generation;
    return _publish(() => _logout());
  }

  Future<void> _logout() async {
    try {
      await StorageService.remove('auth_token');
      await StorageService.remove('server_host');
      await StorageService.remove('current_user');
      await StorageService.remove('server_cookie');
    } catch (e) {
      _log.captureOutput('Failed to clear storage: $e');
    }

    _apiService.clearSession();
    state = const AuthState();
  }

  Future<void> switchUser(User user) {
    ++_generation;
    return _publish(() => _switchUser(user));
  }

  Future<void> _switchUser(User user) async {
    final token = user.token;
    final host = user.host;
    final serverCookie = user.serverCookie;

    if (token != null && host != null) {
      _log.captureOutput(
        '[Auth] Switching user - username: ${user.name}, host: $host',
      );

      if (serverCookie != null && serverCookie.isNotEmpty) {
        await StorageService.setString('server_cookie', serverCookie);
      } else {
        await StorageService.remove('server_cookie');
      }

      _apiService.init(token, host);
      await StorageService.setString('auth_token', token);
      await StorageService.setString('server_host', host);
      await StorageService.setMap('current_user', user.toJson());

      state = state.copyWith(
        currentUser: user,
        token: token,
        host: host,
        isLoading: false,
        isLoggedIn: true,
      );

      _log.captureOutput('[Auth] User switched successfully');
    } else {
      throw Exception('Invalid user data: missing token or host');
    }
  }

  Future<List<User>> getSavedUsers() async {
    final userKeys = StorageService.getAllUserKeys();
    final users = <User>[];

    for (final key in userKeys) {
      if (key != 'current_user' &&
          key != 'auth_token' &&
          key != 'server_host') {
        final userData = StorageService.getUser<Map<String, dynamic>>(key);
        if (userData != null) {
          try {
            users.add(User.fromJson(userData));
          } catch (e) {
            // Invalid user data, remove it
            await StorageService.removeUser(key);
          }
        }
      }
    }

    return users;
  }

  Future<void> saveUser(User user) async {
    final key = 'user_${user.name}_${user.host}';
    await StorageService.setUser(key, user.toJson());
  }

  Future<void> removeUser(User user) async {
    final key = 'user_${user.name}_${user.host}';
    await StorageService.removeUser(key);

    // If removing current user, logout
    if (state.currentUser == user) {
      await logout();
    }
  }

  /// 重新尝试连接（用于从离线模式恢复）
  Future<void> retryConnection() async {
    _log.captureOutput('[Auth] Retrying connection...');
    await _loadCurrentUser();
  }

  void clearError() {
    state = state.copyWith(error: null);
  }
}

// Providers
final authProvider = StateNotifierProvider<AuthNotifier, AuthState>((ref) {
  final apiService = ref.watch(kikoeruApiServiceProvider);
  return AuthNotifier(apiService);
});

// Convenience providers
final isLoggedInProvider = Provider<bool>((ref) {
  return ref.watch(authProvider).isLoggedIn;
});

final currentUserProvider = Provider<User?>((ref) {
  return ref.watch(authProvider).currentUser;
});

final authTokenProvider = Provider<String?>((ref) {
  return ref.watch(authProvider).token;
});

final serverHostProvider = Provider<String?>((ref) {
  return ref.watch(authProvider).host;
});
