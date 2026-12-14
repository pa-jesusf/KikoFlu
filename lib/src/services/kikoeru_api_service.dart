import 'package:dio/dio.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'dart:convert';
import '../models/work.dart';
import '../utils/server_utils.dart';
import '../services/storage_service.dart';
import 'cache_service.dart';
import 'log_service.dart';

final _log = LogService.instance;

void _logOutput(Object? object) => _log.captureOutput(object.toString());

class KikoeruApiService {
  static const String remoteHost = ServerUtils.defaultRemoteHost;
  static const String localHost = ServerUtils.defaultLocalHost;

  late Dio _dio;
  String? _token;
  String? _host;
  int _subtitle = 0; // 1: 带字幕, 0: 不限制 (默认显示所有作品)
  String _order = 'create_date';
  String _sort = 'desc'; // 默认降序排列

  final String? _attemptCookie;

  KikoeruApiService({String? attemptCookie}) : _attemptCookie = attemptCookie {
    _dio = Dio();
    _setupInterceptors();
  }

  void _setupInterceptors() {
    _dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          // 仅在访问官方服务器时设置浏览器 UA，自建服务器使用应用标识
          if (ServerUtils.isOfficialServer(_host)) {
            options.headers['User-Agent'] =
                'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/142.0.0.0 Safari/537.36';
            options.headers['Referer'] = 'https://www.asmr.one/';
            options.headers['Origin'] = 'https://www.asmr.one';
          } else {
            options.headers['User-Agent'] = 'KikoFlu';
          }
          // Dart HttpClient 默认支持 gzip，显式声明可确保服务器知晓
          options.headers['Accept-Encoding'] = 'gzip';

          // 如果配置了服务器Cookie则添加到请求头中
          final cookie = _attemptCookie;
          if (cookie == null) {
            options.headers.addAll(StorageService.serverCookieHeaders);
          } else if (cookie.isNotEmpty) {
            options.headers['Cookie'] = cookie;
          }

          // Add Authorization header if token exists
          // Only exclude for POST requests to auth endpoints (login/register)
          if (_token != null && _token!.isNotEmpty) {
            final isLoginRequest = options.method == 'POST' &&
                options.path.contains('/api/auth/me');
            final isSignupRequest = options.method == 'POST' &&
                (options.path.contains('/api/auth/signup') ||
                    options.path.contains('/api/auth/reg'));

            if (!isLoginRequest && !isSignupRequest) {
              options.headers['Authorization'] = 'Bearer $_token';
            }
          }

          options.connectTimeout = const Duration(seconds: 15);
          options.receiveTimeout = const Duration(seconds: 15);
          handler.next(options);
        },
        onError: (error, handler) async {
          // Handle errors globally
          _logOutput('API Error: ${error.message}');

          // 自动重试连接超时错误（仅重试一次）
          if (error.type == DioExceptionType.connectionTimeout &&
              error.requestOptions.extra['retried'] != true) {
            _logOutput('Connection timeout detected, retrying once...');

            // 标记已重试，避免无限循环
            error.requestOptions.extra['retried'] = true;

            try {
              // 重试请求
              final response = await _dio.fetch(error.requestOptions);
              return handler.resolve(response);
            } catch (e) {
              // 重试也失败，返回错误
              return handler.next(error);
            }
          }

          handler.next(error);
        },
      ),
    );

    _dio.interceptors.add(
      LogInterceptor(
        requestBody: true,
        responseBody: true,
        logPrint: (object) {
          // Custom logging if needed
          _logOutput(object);
        },
      ),
    );
  }

  // 登录验证期间不改动当前账号正在使用的客户端。
  KikoeruApiService forAuthentication(String? cookie) =>
      KikoeruApiService(attemptCookie: cookie ?? '');

  void clearSession() {
    _host = null;
    _token = null;
    _dio.options.baseUrl = '';
  }

  String? get currentToken => _token;
  String? get currentHost => _host;

  void init(String token, String host) {
    _token = token;
    // Handle host configuration properly
    if (host.startsWith('http://') || host.startsWith('https://')) {
      _host = host;
    } else {
      // For remote hosts, use HTTPS; for localhost, use HTTP
      if (host.contains('localhost') ||
          host.startsWith('127.0.0.1') ||
          host.startsWith('192.168.')) {
        _host = 'http://$host';
      } else {
        _host = 'https://$host';
      }
    }
    _dio.options.baseUrl = _host!;

    _logOutput(
        '[API] Initialized - host: $_host, token: ${token.isEmpty ? "empty" : "exists (${token.length} chars)"}');
  }

  // Setters for configuration
  void setOrder(String order) {
    if (_order == order) {
      // Toggle sort direction
      _sort = _sort == 'asc' ? 'desc' : 'asc';
    } else {
      _order = order;
    }
  }

  void setSubtitle(int subtitle) {
    _subtitle = subtitle;
  }

  // Check network connectivity
  Future<bool> isConnected() async {
    final connectivityResult = await Connectivity().checkConnectivity();
    return connectivityResult != ConnectivityResult.none;
  }

  // Test if a host is reachable
  Future<bool> testHostConnection(String host) async {
    try {
      final testDio = Dio();
      testDio.options.connectTimeout = const Duration(seconds: 3);
      testDio.options.receiveTimeout = const Duration(seconds: 3);

      final testHost = host.startsWith('http') ? host : 'https://$host';

      await testDio.get(
        '$testHost/api/health',
        options: Options(
          validateStatus: (status) => status! < 500, // Accept any status < 500
        ),
      );
      return true;
    } catch (e) {
      _logOutput('Host connection test failed for $host: $e');
      return false;
    }
  }

  // Helper to check if we are using the official server
  bool get isOfficialServer => ServerUtils.isOfficialServer(_host);
  bool get _isOfficialServer => isOfficialServer;

  // Helper to fetch combined pages for custom server
  Future<Map<String, dynamic>> _fetchCombinedPages({
    required int page,
    required int pageSize,
    required Future<Map<String, dynamic>> Function(int page) fetcher,
    String listKey = 'works',
    int serverPageSize = 12,
  }) async {
    // Calculate item range
    final startItemIndex = (page - 1) * pageSize;
    final endItemIndex = startItemIndex + pageSize;

    // Calculate server pages
    final startServerPage = (startItemIndex / serverPageSize).floor() + 1;
    final endServerPage = ((endItemIndex - 1) / serverPageSize).floor() + 1;

    List<dynamic> combinedList = [];
    int totalCount = 0;

    // Fetch pages
    final futures = <Future<Map<String, dynamic>>>[];
    for (int p = startServerPage; p <= endServerPage; p++) {
      futures.add(fetcher(p));
    }

    final results = await Future.wait(futures);

    // Merge results
    for (var result in results) {
      // Try to find the list with the given key, or fallback to common keys
      List<dynamic> list = [];
      if (result[listKey] != null) {
        list = (result[listKey] as List?) ?? [];
      } else if (result['works'] != null) {
        list = (result['works'] as List?) ?? [];
      } else if (result['reviews'] != null) {
        list = (result['reviews'] as List?) ?? [];
      }

      combinedList.addAll(list);

      // Try to get total count from any valid response
      if (result['pagination'] != null &&
          result['pagination']['totalCount'] != null) {
        totalCount = result['pagination']['totalCount'];
      }
    }

    // Slice the combined list to match requested page
    final globalStartIndex = (startServerPage - 1) * serverPageSize;
    final localStartIndex = startItemIndex - globalStartIndex;

    List<dynamic> finalItems = [];
    if (localStartIndex < combinedList.length) {
      final localEndIndex = localStartIndex + pageSize;
      final actualEndIndex = localEndIndex > combinedList.length
          ? combinedList.length
          : localEndIndex;
      finalItems = combinedList.sublist(localStartIndex, actualEndIndex);
    }

    return {
      listKey: finalItems,
      'pagination': {
        'currentPage': page,
        'pageSize': pageSize,
        'totalCount': totalCount,
      }
    };
  }

  // Authentication APIs
  Future<Map<String, dynamic>> login(
      String username, String password, String host) async {
    // Set up host first without token
    if (host.startsWith('http://') || host.startsWith('https://')) {
      _host = host;
    } else {
      // For remote hosts, use HTTPS; for localhost, use HTTP
      if (host.contains('localhost') ||
          host.startsWith('127.0.0.1') ||
          host.startsWith('192.168.')) {
        _host = 'http://$host';
      } else {
        _host = 'https://$host';
      }
    }
    _dio.options.baseUrl = _host!;

    if (_isOfficialServer) {
      return _loginOfficial(username, password);
    } else {
      return _loginCustom(username, password);
    }
  }

  Future<Map<String, dynamic>> _loginOfficial(
      String username, String password) async {
    try {
      final response = await _dio.post(
        '/api/auth/me',
        data: {'name': username, 'password': password},
      );

      // If login successful, extract and store token
      if (response.data is Map && response.data['token'] != null) {
        _token = response.data['token'];
      }

      return response.data;
    } catch (e) {
      throw KikoeruApiException('Login failed', e);
    }
  }

  Future<Map<String, dynamic>> _loginCustom(
      String username, String password) async {
    try {
      // Custom/Local server login logic
      // Currently same endpoint but separated for future customization
      final response = await _dio.post(
        '/api/auth/me',
        data: {'name': username, 'password': password},
      );

      // If login successful, extract and store token
      if (response.data is Map && response.data['token'] != null) {
        _token = response.data['token'];
      }

      return response.data;
    } catch (e) {
      throw KikoeruApiException('Login failed', e);
    }
  }

  Future<Map<String, dynamic>> register(
      String username, String password, String host) async {
    // Save the original token at the very beginning
    // This ensures we can restore it if registration fails
    final originalToken = _token;

    // Set up host first without token
    if (host.startsWith('http://') || host.startsWith('https://')) {
      _host = host;
    } else {
      // For remote hosts, use HTTPS; for localhost, use HTTP
      if (host.contains('localhost') ||
          host.startsWith('127.0.0.1') ||
          host.startsWith('192.168.')) {
        _host = 'http://$host';
      } else {
        _host = 'https://$host';
      }
    }
    _dio.options.baseUrl = _host!;

    if (_isOfficialServer) {
      return _registerOfficial(username, password, originalToken);
    } else {
      return _registerCustom(username, password, originalToken);
    }
  }

  Future<Map<String, dynamic>> _registerOfficial(
      String username, String password, String? originalToken) async {
    try {
      // Step 1: Get recommender UUID
      String recommenderUuid =
          '766cc58d-7f1e-4958-9a93-913400f378dc'; // Default recommender

      try {
        // Clear token to get registration info
        // (with token, this endpoint returns recommendations; without token, returns registration info)
        _token = null;

        final recommenderResponse = await _dio.post(
          '/api/recommender/recommend-for-user',
          data: {
            'keyword': ' ',
            'page': 1,
            'pageSize': 20,
          },
        );

        // Try to get recommender UUID from response
        if (recommenderResponse.data is Map) {
          if (recommenderResponse.data['uuid'] != null) {
            recommenderUuid = recommenderResponse.data['uuid'];
          } else if (recommenderResponse.data['recommenderUuid'] != null) {
            recommenderUuid = recommenderResponse.data['recommenderUuid'];
          }
        }
      } catch (e) {
        // If getting recommender fails, use default UUID
        _logOutput('Failed to get recommender, using default: $e');
      }

      // Step 2: Register with recommender UUID
      // Token is already cleared from step 1
      final response = await _dio.post(
        '/api/auth/reg',
        data: {
          'name': username,
          'password': password,
          'recommenderUuid': recommenderUuid,
        },
      );

      // If registration successful, extract and store token
      if (response.data is Map && response.data['token'] != null) {
        _token = response.data['token'];
      } else {
        // If no token returned, restore original token
        _token = originalToken;
      }

      return response.data;
    } catch (e) {
      // IMPORTANT: Restore original token on failure
      // This prevents logged-in users from losing their session
      _token = originalToken;
      throw KikoeruApiException('Registration failed', e);
    }
  }

  Future<Map<String, dynamic>> _registerCustom(
      String username, String password, String? originalToken) async {
    try {
      // Custom server registration might be simpler or different
      // For now, we'll use a simplified version without recommender logic
      // assuming local servers might not have the recommender system set up same way

      // Clear token for registration
      _token = null;

      final response = await _dio.post(
        '/api/auth/reg',
        data: {
          'name': username,
          'password': password,
          // 'recommenderUuid': ... // Skip recommender for custom server if not needed
        },
      );

      // If registration successful, extract and store token
      if (response.data is Map && response.data['token'] != null) {
        _token = response.data['token'];
      } else {
        // If no token returned, restore original token
        _token = originalToken;
      }

      return response.data;
    } catch (e) {
      _token = originalToken;
      throw KikoeruApiException('Registration failed', e);
    }
  }

  Future<Map<String, dynamic>> getUserInfo() async {
    if (_isOfficialServer) {
      return _getUserInfoOfficial();
    } else {
      return _getUserInfoCustom();
    }
  }

  Future<Map<String, dynamic>> _getUserInfoOfficial() async {
    try {
      final response = await _dio.get('/api/auth/me');
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to get user info', e);
    }
  }

  Future<Map<String, dynamic>> _getUserInfoCustom() async {
    try {
      final response = await _dio.get('/api/auth/me');
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to get user info', e);
    }
  }

  // Works APIs
  Future<Map<String, dynamic>> getWorks({
    int page = 1,
    int pageSize = 40,
    String? order,
    String? sort,
    int? subtitle,
    int? seed,
  }) async {
    if (_isOfficialServer) {
      return _getWorksOfficial(
        page: page,
        pageSize: pageSize,
        order: order,
        sort: sort,
        subtitle: subtitle,
        seed: seed,
      );
    } else {
      return _getWorksCustom(
        page: page,
        pageSize: pageSize,
        order: order,
        sort: sort,
        subtitle: subtitle,
        seed: seed,
      );
    }
  }

  Future<Map<String, dynamic>> _getWorksOfficial({
    int page = 1,
    int pageSize = 40,
    String? order,
    String? sort,
    int? subtitle,
    int? seed,
  }) async {
    try {
      final queryParams = {
        'page': page,
        'pageSize': pageSize,
        'order': order ?? _order,
        'sort': sort ?? _sort,
        'subtitle': subtitle ?? _subtitle,
        'seed': seed ?? (21),
      };

      final response = await _dio.get(
        '/api/works',
        queryParameters: queryParams,
      );
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to get works', e);
    }
  }

  Future<Map<String, dynamic>> _getWorksCustom({
    int page = 1,
    int pageSize = 40,
    String? order,
    String? sort,
    int? subtitle,
    int? seed,
  }) async {
    return _fetchCombinedPages(
      page: page,
      pageSize: pageSize,
      fetcher: (p) async {
        try {
          // Handle local backend compatibility for sort order
          String effectiveOrder = order ?? _order;
          int? nsfwParam;

          if (effectiveOrder == 'create_date') {
            effectiveOrder = 'release';
          } else if (effectiveOrder == 'nsfw') {
            effectiveOrder = 'release';
            nsfwParam = 1;
          }

          final queryParams = {
            'page': p,
            'pageSize': 12, // Force 12 for custom server
            'order': effectiveOrder,
            'sort': sort ?? _sort,
            'lyric': (subtitle ?? _subtitle) == 1 ? 'local' : '',
            'seed': seed ?? (21),
            if (nsfwParam != null) 'nsfw': nsfwParam,
          };

          final response = await _dio.get(
            '/api/works',
            queryParameters: queryParams,
          );
          return response.data;
        } catch (e) {
          throw KikoeruApiException('Failed to get works', e);
        }
      },
    );
  }

  // Get popular recommended works (max 100 items, no sorting)
  Future<Map<String, dynamic>> getPopularWorks({
    int page = 1,
    int pageSize = 20,
    String? keyword,
    int? subtitle,
    List<String>? withPlaylistStatus,
  }) async {
    if (_isOfficialServer) {
      return _getPopularWorksOfficial(
        page: page,
        pageSize: pageSize,
        keyword: keyword,
        subtitle: subtitle,
        withPlaylistStatus: withPlaylistStatus,
      );
    } else {
      return _getPopularWorksCustom(
        page: page,
        pageSize: pageSize,
        keyword: keyword,
        subtitle: subtitle,
        withPlaylistStatus: withPlaylistStatus,
      );
    }
  }

  Future<Map<String, dynamic>> _getPopularWorksOfficial({
    int page = 1,
    int pageSize = 20,
    String? keyword,
    int? subtitle,
    List<String>? withPlaylistStatus,
  }) async {
    try {
      final data = {
        'keyword': keyword ?? ' ',
        'page': page,
        'pageSize': pageSize,
        'subtitle': subtitle ?? 0,
        'localSubtitledWorks': [],
        'withPlaylistStatus': withPlaylistStatus ?? [],
      };

      final response = await _dio.post(
        '/api/recommender/popular',
        data: data,
      );
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to get popular works', e);
    }
  }

  Future<Map<String, dynamic>> _getPopularWorksCustom({
    int page = 1,
    int pageSize = 20,
    String? keyword,
    int? subtitle,
    List<String>? withPlaylistStatus,
  }) async {
    return _fetchCombinedPages(
      page: page,
      pageSize: pageSize,
      fetcher: (p) async {
        try {
          // Custom backend doesn't have recommender, use /api/works with dl_count sort
          final queryParams = {
            'page': p,
            'pageSize': 12, // Force 12 for custom server
            'order': 'dl_count',
            'sort': 'desc',
            'lyric': (subtitle ?? 0) == 1 ? 'local' : '',
          };

          final response = await _dio.get(
            '/api/works',
            queryParameters: queryParams,
          );
          return response.data;
        } catch (e) {
          throw KikoeruApiException('Failed to get popular works', e);
        }
      },
    );
  }

  // Get recommended works for user (max 100 items, no sorting)
  // This endpoint returns registration info when not logged in,
  // and returns recommended works when logged in with token
  Future<Map<String, dynamic>> getRecommendedWorks({
    required String recommenderUuid,
    int page = 1,
    int pageSize = 20,
    String? keyword,
    int? subtitle,
    List<String>? withPlaylistStatus,
  }) async {
    if (_isOfficialServer) {
      return _getRecommendedWorksOfficial(
        recommenderUuid: recommenderUuid,
        page: page,
        pageSize: pageSize,
        keyword: keyword,
        subtitle: subtitle,
        withPlaylistStatus: withPlaylistStatus,
      );
    } else {
      return _getRecommendedWorksCustom(
        page: page,
        pageSize: pageSize,
        keyword: keyword,
        subtitle: subtitle,
        withPlaylistStatus: withPlaylistStatus,
      );
    }
  }

  Future<Map<String, dynamic>> _getRecommendedWorksOfficial({
    required String recommenderUuid,
    int page = 1,
    int pageSize = 20,
    String? keyword,
    int? subtitle,
    List<String>? withPlaylistStatus,
  }) async {
    try {
      final data = {
        'keyword': keyword ?? ' ',
        'recommenderUuid': recommenderUuid,
        'page': page,
        'pageSize': pageSize,
        'subtitle': subtitle ?? 0,
        'localSubtitledWorks': [],
        'withPlaylistStatus': withPlaylistStatus ?? [],
      };

      final response = await _dio.post(
        '/api/recommender/recommend-for-user',
        data: data,
      );
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to get recommended works', e);
    }
  }

  Future<Map<String, dynamic>> _getRecommendedWorksCustom({
    int page = 1,
    int pageSize = 20,
    String? keyword,
    int? subtitle,
    List<String>? withPlaylistStatus,
  }) async {
    return _fetchCombinedPages(
      page: page,
      pageSize: pageSize,
      fetcher: (p) async {
        try {
          // Custom backend doesn't have recommender, use /api/works with random sort
          final queryParams = {
            'page': p,
            'pageSize': 12, // Force 12 for custom server
            'order': 'random',
            'sort': 'desc',
            'lyric': (subtitle ?? 0) == 1 ? 'local' : '',
            'seed': DateTime.now().millisecondsSinceEpoch % 1000, // Random seed
          };

          final response = await _dio.get(
            '/api/works',
            queryParameters: queryParams,
          );
          return response.data;
        } catch (e) {
          throw KikoeruApiException('Failed to get recommended works', e);
        }
      },
    );
  }

  Future<Map<String, dynamic>> getWork(int workId,
      {bool forceRefresh = false}) async {
    if (_isOfficialServer) {
      return _getWorkOfficial(workId, forceRefresh: forceRefresh);
    } else {
      return _getWorkCustom(workId, forceRefresh: forceRefresh);
    }
  }

  Future<Map<String, dynamic>> _getWorkOfficial(int workId,
      {required bool forceRefresh}) async {
    try {
      // 1. 先检查缓存
      if (!forceRefresh) {
        final cachedData = await CacheService.getCachedWorkDetail(workId);
        if (cachedData != null) {
          _logOutput('[API] 作品详情缓存命中: $workId');
          return cachedData;
        }
      }

      // 2. 缓存未命中，从网络获取
      _logOutput(forceRefresh
          ? '[API] 强制刷新作品详情: $workId'
          : '[API] 作品详情缓存未命中，从网络获取: $workId');
      final response = await _dio.get('/api/work/$workId?v=2');
      final data = response.data as Map<String, dynamic>;

      // 3. 保存到缓存
      await CacheService.cacheWorkDetail(workId, data);

      return data;
    } catch (e) {
      throw KikoeruApiException('Failed to get work', e);
    }
  }

  Future<Map<String, dynamic>> _getWorkCustom(int workId,
      {required bool forceRefresh}) async {
    try {
      // 1. 先检查缓存
      if (!forceRefresh) {
        final cachedData = await CacheService.getCachedWorkDetail(workId);
        if (cachedData != null) {
          _logOutput('[API] 作品详情缓存命中: $workId');
          return cachedData;
        }
      }

      // 2. 缓存未命中，从网络获取
      _logOutput(forceRefresh
          ? '[API] 强制刷新作品详情: $workId'
          : '[API] 作品详情缓存未命中，从网络获取: $workId');
      final metadataResponse = await _dio.get('/api/work/$workId');
      final data = metadataResponse.data as Map<String, dynamic>;

      // 3. 保存到缓存
      await CacheService.cacheWorkDetail(workId, data);

      return data;
    } catch (e) {
      throw KikoeruApiException('Failed to get work', e);
    }
  }

  Future<Map<String, dynamic>> getWorksByTag({
    required int tagId,
    int page = 1,
    int pageSize = 40,
    String? order,
    String? sort,
    int? subtitle,
    int? seed,
  }) async {
    if (!_isOfficialServer) {
      return _fetchCombinedPages(
        page: page,
        pageSize: pageSize,
        fetcher: (p) async {
          try {
            final queryParams = {
              'page': p,
              'pageSize': 12, // Force 12 for custom server
              'order': order ?? _order,
              'sort': sort ?? _sort,
              'lyric': (subtitle ?? _subtitle) == 1 ? 'local' : '',
              'seed': seed ?? (21),
            };

            final response = await _dio.get(
              '/api/tags/$tagId/works',
              queryParameters: queryParams,
            );
            return response.data;
          } catch (e) {
            throw KikoeruApiException('Failed to get works by tag', e);
          }
        },
      );
    }

    try {
      final queryParams = {
        'page': page,
        'pageSize': pageSize,
        'order': order ?? _order,
        'sort': sort ?? _sort,
        'subtitle': subtitle ?? _subtitle,
        'seed': seed ?? (21),
      };

      final response = await _dio.get(
        '/api/tags/$tagId/works',
        queryParameters: queryParams,
      );
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to get works by tag', e);
    }
  }

  Future<Map<String, dynamic>> getWorksByVa({
    required String vaId,
    int page = 1,
    int pageSize = 40,
    String? order,
    String? sort,
    int? subtitle,
    int? seed,
  }) async {
    if (!_isOfficialServer) {
      return _fetchCombinedPages(
        page: page,
        pageSize: pageSize,
        fetcher: (p) async {
          try {
            final queryParams = {
              'page': p,
              'pageSize': 12, // Force 12 for custom server
              'order': order ?? _order,
              'sort': sort ?? _sort,
              'lyric': (subtitle ?? _subtitle) == 1 ? 'local' : '',
              'seed': seed ?? (21),
            };

            final response = await _dio.get(
              '/api/vas/$vaId/works',
              queryParameters: queryParams,
            );
            return response.data;
          } catch (e) {
            throw KikoeruApiException('Failed to get works by VA', e);
          }
        },
      );
    }

    try {
      final queryParams = {
        'page': page,
        'pageSize': pageSize,
        'order': order ?? _order,
        'sort': sort ?? _sort,
        'subtitle': subtitle ?? _subtitle,
        'seed': seed ?? (21),
      };

      final response = await _dio.get(
        '/api/vas/$vaId/works',
        queryParameters: queryParams,
      );
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to get works by VA', e);
    }
  }

  // Search API - 新版搜索接口
  Future<Map<String, dynamic>> searchWorks({
    required String keyword, // 搜索关键词（可以是组合的搜索条件）
    int page = 1,
    int pageSize = 40,
    String? order,
    String? sort,
    int? subtitle,
    int? seed,
    bool includeTranslationWorks = true,
  }) async {
    if (_isOfficialServer) {
      return _searchWorksOfficial(
        keyword: keyword,
        page: page,
        pageSize: pageSize,
        order: order,
        sort: sort,
        subtitle: subtitle,
        includeTranslationWorks: includeTranslationWorks,
      );
    } else {
      return _searchWorksCustom(
        keyword: keyword,
        page: page,
        pageSize: pageSize,
        order: order,
        sort: sort,
        subtitle: subtitle,
        seed: seed,
        includeTranslationWorks: includeTranslationWorks,
      );
    }
  }

  Future<Map<String, dynamic>> _searchWorksOfficial({
    required String keyword,
    int page = 1,
    int pageSize = 40,
    String? order,
    String? sort,
    int? subtitle,
    bool includeTranslationWorks = true,
  }) async {
    try {
      // URL编码关键词
      final encodedKeyword = Uri.encodeComponent(keyword);

      final queryParams = <String, dynamic>{
        'page': page,
        'pageSize': pageSize,
        'order': order ?? _order,
        'sort': sort ?? _sort,
        'subtitle': subtitle ?? _subtitle,
        'includeTranslationWorks': includeTranslationWorks,
      };

      final response = await _dio.get(
        '/api/search/$encodedKeyword',
        queryParameters: queryParams,
      );
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to search works', e);
    }
  }

  Future<Map<String, dynamic>> _searchWorksCustom({
    required String keyword,
    int page = 1,
    int pageSize = 40,
    String? order,
    String? sort,
    int? subtitle,
    int? seed,
    bool includeTranslationWorks = true,
  }) async {
    try {
      // Handle local backend compatibility for sort order
      String effectiveOrder = order ?? _order;
      if (effectiveOrder == 'create_date') {
        effectiveOrder = 'release';
      }

      // Construct the JSON keyword structure for custom backend
      dynamic keywordValue;
      int? nsfwParam = 0; // 默认为空

      try {
        // 尝试解析 keyword 是否已经是 JSON 格式 (例如聚合搜索的结构)
        // 如果是合法的 JSON 列表，则直接使用，不再封装
        final decoded = jsonDecode(keyword);
        if (decoded is List) {
          keywordValue = keyword;
        } else {
          throw const FormatException('Not a list');
        }
      } catch (_) {
        // 解析自定义格式，如 "$tag:value$ $circle:value$ keyword"
        final List<Map<String, dynamic>> conditions = [];
        final regex = RegExp(r'\$(-?)([a-zA-Z]+):([^$]+)\$');
        String remainingText = keyword;

        final matches = regex.allMatches(keyword);
        for (final match in matches) {
          final isExclude = match.group(1) == '-';
          final type = match.group(2);
          final value = match.group(3);

          // 目前仅处理包含逻辑，排除逻辑因后端格式未知暂跳过
          if (!isExclude && value != null) {
            if (type == 'tag') {
              // t=3: Tag, d=0 (placeholder for ID), name=TagName
              conditions.add({'t': 3, 'd': 0, 'name': value});
            } else if (type == 'va' || type == 'circle') {
              // t=2: VA/Circle, d="0" (placeholder for UUID), name=Name
              conditions.add({'t': 2, 'd': "0", 'name': value});
            } else if (type == 'age') {
              if (value == 'general') {
                nsfwParam = 1;
              } else if (value == 'adult') {
                nsfwParam = 2;
              }
              // r15 不支持，忽略
            }
          }

          remainingText = remainingText.replaceFirst(match.group(0)!, '');
        }

        final plainText = remainingText.trim();
        if (plainText.isNotEmpty) {
          // Check if it is an RJ number
          if (RegExp(r'^[Rr][Jj]\d+$', caseSensitive: false)
              .hasMatch(plainText)) {
            conditions
                .add({'t': 5, 'd': plainText.toUpperCase(), 'name': plainText});
          } else {
            conditions.add({'t': 1, 'd': plainText, 'name': plainText});
          }
        }

        // 如果解析后为空（例如只有排除条件或无匹配），且原关键词不为空，则作为普通文本搜索
        if (conditions.isEmpty && keyword.isNotEmpty) {
          conditions.add({'t': 1, 'd': keyword, 'name': keyword});
        }

        // 尝试解析 ID (Tag/VA/Circle)
        // 因为后端搜索需要具体的 ID (d字段)，而不仅仅是名称
        if (conditions.isNotEmpty) {
          // 预加载所有 Tags 和 VAs (如果需要)
          // 注意：这可能会有性能影响，但在搜索时通常可以接受
          List<Tag>? allTags;
          List<Va>? allVas;
          List<dynamic>? allCircles;

          for (var i = 0; i < conditions.length; i++) {
            final condition = conditions[i];
            final name = condition['name'] as String;

            // Resolve Tag ID
            if (condition['t'] == 3 && condition['d'] == 0) {
              try {
                // Lazy load tags
                if (allTags == null) {
                  final tagsData = await getAllTags();
                  allTags = tagsData.map((json) => Tag.fromJson(json)).toList();
                }

                // Find exact match (case-insensitive)
                final tag = allTags.firstWhere(
                  (t) => t.name.toLowerCase() == name.toLowerCase(),
                  orElse: () => throw Exception('Tag not found'),
                );
                condition['d'] = tag.id;
              } catch (e) {
                _logOutput('[API] Failed to resolve tag ID for "$name": $e');
                // Fallback to text search if tag not found
                condition['t'] = 1;
                condition['d'] = name;
              }
            }
            // Resolve VA/Circle ID
            else if (condition['t'] == 2 && condition['d'] == "0") {
              // Try VA first
              bool resolved = false;
              try {
                if (allVas == null) {
                  final vasData = await getAllVas();
                  allVas = vasData.map((json) => Va.fromJson(json)).toList();
                }

                final va = allVas.firstWhere(
                  (v) => v.name.toLowerCase() == name.toLowerCase(),
                  orElse: () => throw Exception('VA not found'),
                );
                condition['d'] = va.id;
                resolved = true;
              } catch (_) {
                // Not a VA, try Circle
              }

              if (!resolved) {
                try {
                  allCircles ??= await getAllCircles();
                } catch (_) {
                  // Not found
                }

                if (!resolved) {
                  condition['t'] = 1;
                  condition['d'] = name;
                }
              }
            }
          }
        }

        keywordValue = jsonEncode(conditions);
      }

      return _fetchCombinedPages(
        page: page,
        pageSize: pageSize,
        fetcher: (p) async {
          final queryParams = <String, dynamic>{
            'keyword': keywordValue,
            'page': p,
            'pageSize': 12, // Force 12 for custom server
            'order': effectiveOrder,
            'sort': sort ?? _sort,
            'isAdvance': 1, // Enable advanced search mode
            if (nsfwParam != null) 'nsfw': nsfwParam,
            'lyric': (subtitle ?? _subtitle) == 1 ? 'local' : '',
            'seed': seed ?? 0, // Default seed
          };

          final response = await _dio.get(
            '/api/search',
            queryParameters: queryParams,
          );
          return response.data;
        },
      );
    } catch (e) {
      throw KikoeruApiException('Failed to search works', e);
    }
  }

  // Tags API
  Future<List<dynamic>> getAllTags() async {
    try {
      final response = await _dio.get('/api/tags/');
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to get tags', e);
    }
  }

  Future<List<Tag>> searchTags(String query) async {
    try {
      final tags = await getAllTags();
      final filteredTags = tags
          .where((tag) => tag['name']
              .toString()
              .toLowerCase()
              .contains(query.toLowerCase()))
          .map((tag) => Tag.fromJson(tag))
          .toList();
      return filteredTags;
    } catch (e) {
      throw KikoeruApiException('Failed to search tags', e);
    }
  }

  // VAs API
  Future<List<dynamic>> getAllVas() async {
    try {
      final response = await _dio.get('/api/vas/');
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to get VAs', e);
    }
  }

  Future<List<Va>> searchVas(String query) async {
    try {
      final vas = await getAllVas();
      final filteredVas = vas
          .where((va) =>
              va['name'].toString().toLowerCase().contains(query.toLowerCase()))
          .map((va) => Va.fromJson(va))
          .toList();
      return filteredVas;
    } catch (e) {
      throw KikoeruApiException('Failed to search VAs', e);
    }
  }

  // Circles API
  Future<List<dynamic>> getAllCircles() async {
    try {
      final response = await _dio.get('/api/circles/');
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to get circles', e);
    }
  }

  // Tracks API
  Future<List<dynamic>> getWorkTracks(int workId,
      {bool forceRefresh = false}) async {
    try {
      // 1. 尝试从缓存获取
      if (!forceRefresh) {
        final cachedJson = await CacheService.getCachedWorkTracks(workId);
        if (cachedJson != null) {
          _logOutput('[API] 从缓存加载作品文件列表: $workId');
          return jsonDecode(cachedJson) as List<dynamic>;
        }
      }

      // 2. 缓存未命中，从网络获取
      if (forceRefresh) {
        _logOutput('[API] 强制刷新作品文件列表: $workId');
      }
      final response = await _dio.get('/api/tracks/$workId');
      final tracks = response.data as List<dynamic>;

      // 3. 保存到缓存
      await CacheService.cacheWorkTracks(workId, jsonEncode(tracks));
      _logOutput('[API] 已缓存作品文件列表: $workId');

      return tracks;
    } catch (e) {
      throw KikoeruApiException('Failed to get tracks', e);
    }
  }

  // 歌词 API（Kikoeru 2.x：query-lrc / fetch-lrc / check-lrc，包含 AI 生成歌词）
  /// 返回 {result, lyricList:[{title,hash,ext,isAI,matchLevel,...}]} 或 null。
  Future<Map<String, dynamic>?> queryLrc(int workId, int trackIndex) async {
    try {
      final r = await _dio.get('/api/media/query-lrc/$workId/$trackIndex');
      final d = r.data;
      return (d is Map) ? Map<String, dynamic>.from(d) : null;
    } catch (e) {
      _logOutput('query-lrc 失败: $e');
      return null;
    }
  }

  /// 返回 {result, hash, lyricExtension, lrc:[{time(ms),text,...}]} 或 null。
  Future<Map<String, dynamic>?> fetchLrc(int workId, String hash, bool isAI) async {
    try {
      final r =
          await _dio.get('/api/media/fetch-lrc/$workId/$hash/${isAI ? 1 : 0}');
      final d = r.data;
      return (d is Map) ? Map<String, dynamic>.from(d) : null;
    } catch (e) {
      _logOutput('fetch-lrc 失败: $e');
      return null;
    }
  }

  /// 一次性择优（本地+AI），返回 {result, hash, lyricExtension, lrc:[...]} 或 null。
  Future<Map<String, dynamic>?> checkLrc(int workId, int trackIndex) async {
    try {
      final r = await _dio.get('/api/media/check-lrc/$workId/$trackIndex');
      final d = r.data;
      return (d is Map) ? Map<String, dynamic>.from(d) : null;
    } catch (e) {
      _logOutput('check-lrc 失败: $e');
      return null;
    }
  }

  // Reviews API
  Future<Map<String, dynamic>> getWorkReviews(int workId,
      {int page = 1, int pageSize = 20}) async {
    if (_isOfficialServer) {
      return _getWorkReviewsOfficial(workId, page: page, pageSize: pageSize);
    } else {
      return _getWorkReviewsCustom(workId, page: page, pageSize: pageSize);
    }
  }

  Future<Map<String, dynamic>> _getWorkReviewsOfficial(int workId,
      {int page = 1, int pageSize = 20}) async {
    try {
      final response = await _dio.get(
        '/api/review/$workId',
        queryParameters: {
          'page': page,
          'pageSize': pageSize,
        },
      );
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to get reviews', e);
    }
  }

  Future<Map<String, dynamic>> _getWorkReviewsCustom(int workId,
      {int page = 1, int pageSize = 20}) async {
    // Local backend does not support getting reviews for a specific work
    // Return empty structure to avoid errors
    return {
      'reviews': [],
      'pagination': {
        'currentPage': 1,
        'pageSize': pageSize,
        'totalCount': 0,
      }
    };
  }

  /// 获取当前账户的 Review/收藏状态列表
  /// 支持的 filter: marked, listening, listened, replay, postponed
  /// 传入 null 或空字符串时为全部
  Future<Map<String, dynamic>> getMyReviews({
    int page = 1,
    int pageSize = 20,
    String? filter,
    String order = 'updated_at',
    String sort = 'desc',
  }) async {
    if (!_isOfficialServer) {
      return _fetchCombinedPages(
        page: page,
        pageSize: pageSize,
        fetcher: (p) async {
          try {
            final query = <String, dynamic>{
              'page': p,
              'pageSize': 12, // Force 12 for custom server
              'order': order,
              'sort': sort,
            };
            if (filter != null && filter.isNotEmpty) {
              query['filter'] = filter;
            }
            final response = await _dio.get(
              '/api/review',
              queryParameters: query,
            );
            return response.data;
          } catch (e) {
            throw KikoeruApiException('Failed to get my reviews', e);
          }
        },
      );
    }

    // Official server also has a limit of 20 items per page for reviews
    return _fetchCombinedPages(
      page: page,
      pageSize: pageSize,
      serverPageSize: 20,
      fetcher: (p) async {
        try {
          final query = <String, dynamic>{
            'page': p,
            'pageSize': 20, // Force 20 for official server
            'order': order,
            'sort': sort,
          };
          if (filter != null && filter.isNotEmpty) {
            query['filter'] = filter;
          }
          final response = await _dio.get(
            '/api/review',
            queryParameters: query,
          );
          return response.data;
        } catch (e) {
          throw KikoeruApiException('Failed to get my reviews', e);
        }
      },
    );
  }

  /// 更新作品的收藏/进度状态
  Future<Map<String, dynamic>> updateReviewProgress(
    int workId, {
    String? progress,
    int? rating,
    String? reviewText,
  }) async {
    if (_isOfficialServer) {
      return _updateReviewProgressOfficial(workId,
          progress: progress, rating: rating, reviewText: reviewText);
    } else {
      return _updateReviewProgressCustom(workId,
          progress: progress, rating: rating, reviewText: reviewText);
    }
  }

  Future<Map<String, dynamic>> _updateReviewProgressOfficial(
    int workId, {
    String? progress,
    int? rating,
    String? reviewText,
  }) async {
    try {
      final data = <String, dynamic>{
        'work_id': workId,
      };
      if (progress != null) data['progress'] = progress;
      if (rating != null) data['rating'] = rating;
      if (reviewText != null) data['review_text'] = reviewText;

      final response = await _dio.put(
        '/api/review',
        data: data,
      );

      await CacheService.invalidateWorkDetailCache(workId);
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to update review progress', e);
    }
  }

  Future<Map<String, dynamic>> _updateReviewProgressCustom(
    int workId, {
    String? progress,
    int? rating,
    String? reviewText,
  }) async {
    _logOutput(
        '[API] 更新评论状态: workId=$workId, progress=$progress, rating=$rating, reviewText=${reviewText != null ? "exists" : "null"}');
    try {
      final data = <String, dynamic>{
        'work_id': workId,
      };
      final queryParams = <String, dynamic>{};

      if (progress != null) {
        data['progress'] = progress;
      } else {
        queryParams['starOnly'] = true;
      }
      if (rating != null) {
        data['rating'] = rating;
      } else {
        queryParams['starOnly'] = false;
        queryParams['progressOnly'] = true;
      }
      if (reviewText != null) data['review_text'] = reviewText;
      if ((progress != null && rating != null) || reviewText != null) {
        queryParams['starOnly'] = false;
      }

      final response = await _dio.put(
        '/api/review',
        data: data,
        queryParameters: queryParams,
      );

      // 更新成功后清除该作品的详情缓存，确保下次获取最新状态
      await CacheService.invalidateWorkDetailCache(workId);

      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to update review progress', e);
    }
  }

  /// 删除作品的评论/收藏状态
  Future<void> deleteReview(int workId) async {
    if (_isOfficialServer) {
      await _deleteReviewOfficial(workId);
    } else {
      await _deleteReviewCustom(workId);
    }
  }

  Future<void> _deleteReviewOfficial(int workId) async {
    try {
      await _dio.delete(
        '/api/review',
        queryParameters: {'work_id': workId},
      );
      await CacheService.invalidateWorkDetailCache(workId);
    } catch (e) {
      throw KikoeruApiException('Failed to delete review', e);
    }
  }

  Future<void> _deleteReviewCustom(int workId) async {
    try {
      await _dio.delete(
        '/api/review',
        queryParameters: {'work_id': workId},
      );

      // 删除成功后清除该作品的详情缓存，确保下次获取最新状态
      await CacheService.invalidateWorkDetailCache(workId);
    } catch (e) {
      throw KikoeruApiException('Failed to delete review', e);
    }
  }

  /// 投票作品标签
  /// status: 0=取消投票, 1=支持, 2=反对
  Future<Map<String, dynamic>> voteWorkTag({
    required int workId,
    required int tagId,
    required int status,
  }) async {
    try {
      final response = await _dio.post(
        '/api/vote/vote-work-tag',
        data: {
          'workID': workId,
          'tagID': tagId,
          'status': status,
        },
      );

      // 投票成功后清除该作品的详情缓存，确保下次获取最新状态
      await CacheService.invalidateWorkDetailCache(workId);

      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to vote work tag', e);
    }
  }

  /// 添加标签到作品
  /// tagIds: 要添加的标签ID数组
  Future<Map<String, dynamic>> attachTagsToWork({
    required int workId,
    required List<int> tagIds,
  }) async {
    try {
      final response = await _dio.post(
        '/api/vote/attach-tags-to-work',
        data: {
          'workID': workId,
          'tagIDs': tagIds,
        },
      );

      // 添加成功后清除该作品的详情缓存，确保下次获取最新状态
      await CacheService.invalidateWorkDetailCache(workId);

      return response.data;
    } on DioException catch (e) {
      // 检查是否是需要绑定邮箱的错误
      if (e.response?.statusCode == 400) {
        final errorData = e.response?.data;
        if (errorData is Map &&
            errorData['error'] == 'vote.mustBindEmailFirst') {
          throw KikoeruApiException(
            'Must bind email first',
            'vote.mustBindEmailFirst',
          );
        }
      }
      throw KikoeruApiException('Failed to attach tags to work', e);
    } catch (e) {
      throw KikoeruApiException('Failed to attach tags to work', e);
    }
  }

  // Favorites API
  Future<Map<String, dynamic>> getFavorites(
      {int page = 1, int pageSize = 20}) async {
    if (!_isOfficialServer) {
      return _fetchCombinedPages(
        page: page,
        pageSize: pageSize,
        fetcher: (p) async {
          try {
            final response = await _dio.get(
              '/api/favourites',
              queryParameters: {
                'page': p,
                'pageSize': 12, // Force 12 for custom server
              },
            );
            return response.data;
          } catch (e) {
            throw KikoeruApiException('Failed to get favorites', e);
          }
        },
      );
    }

    // Official server might also have a limit for favorites, applying similar logic
    return _fetchCombinedPages(
      page: page,
      pageSize: pageSize,
      serverPageSize: 20,
      fetcher: (p) async {
        try {
          final response = await _dio.get(
            '/api/favourites',
            queryParameters: {
              'page': p,
              'pageSize': 20, // Force 20 for official server
            },
          );
          return response.data;
        } catch (e) {
          throw KikoeruApiException('Failed to get favorites', e);
        }
      },
    );
  }

  Future<void> addToFavorites(int workId) async {
    try {
      await _dio.put('/api/favourites/$workId');
    } catch (e) {
      throw KikoeruApiException('Failed to add to favorites', e);
    }
  }

  Future<void> removeFromFavorites(int workId) async {
    try {
      await _dio.delete('/api/favourites/$workId');
    } catch (e) {
      throw KikoeruApiException('Failed to remove from favorites', e);
    }
  }

  // Playlists API
  Future<List<dynamic>> getPlaylists() async {
    try {
      final response = await _dio.get('/api/playlists');
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to get playlists', e);
    }
  }

  /// 获取用户的播放列表（需要token）
  /// page: 页码（从1开始）
  /// pageSize: 每页数量
  /// filterBy: 筛选条件（固定为'all'）
  Future<Map<String, dynamic>> getUserPlaylists({
    int page = 1,
    int pageSize = 20,
    String filterBy = 'all',
  }) async {
    try {
      final response = await _dio.get(
        '/api/playlist/get-playlists',
        queryParameters: {
          'page': page,
          'pageSize': pageSize,
          'filterBy': filterBy,
        },
      );
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to get user playlists', e);
    }
  }

  /// 创建播放列表（需要token）
  /// name: 播放列表名称（必填）
  /// privacy: 隐私设置 0=私享(只有您可以观看), 1=不公开(知道链接的人才能观看), 2=公开(任何人都可以观看)
  /// locale: 语言区域，默认'zh-CN'
  /// description: 描述（可选）
  /// works: 作品ID列表，默认为空列表
  Future<Map<String, dynamic>> createPlaylist({
    required String name,
    int privacy = 0,
    String locale = 'zh-CN',
    String? description,
    List<int>? works,
  }) async {
    try {
      final data = {
        'name': name,
        'privacy': privacy,
        'locale': locale,
        'works': works ?? [],
      };

      if (description != null && description.isNotEmpty) {
        data['description'] = description;
      }

      final response = await _dio.post(
        '/api/playlist/create-playlist',
        data: data,
      );
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to create playlist', e);
    }
  }

  /// 添加(收藏)别人的播放列表
  Future<Map<String, dynamic>> likePlaylist(String playlistId) async {
    try {
      final response = await _dio.post(
        '/api/playlist/like-playlist',
        data: {'id': playlistId},
      );
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to like playlist', e);
    }
  }

  /// 取消收藏播放列表（删除不属于自己的播放列表）
  Future<Map<String, dynamic>> removeLikePlaylist(String playlistId) async {
    try {
      final response = await _dio.post(
        '/api/playlist/remove-like-playlist',
        data: {'id': playlistId},
      );
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to remove liked playlist', e);
    }
  }

  /// 删除自己创建的播放列表
  Future<Map<String, dynamic>> deletePlaylist(String playlistId) async {
    try {
      final response = await _dio.post(
        '/api/playlist/delete-playlist',
        data: {'id': playlistId},
      );
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to delete playlist', e);
    }
  }

  /// 编辑播放列表元数据
  Future<Map<String, dynamic>> editPlaylistMetadata({
    required String id,
    required String name,
    required int privacy,
    required String description,
  }) async {
    try {
      final response = await _dio.post(
        '/api/playlist/edit-playlist-metadata',
        data: {
          'id': id,
          'data': {
            'name': name,
            'privacy': privacy,
            'description': description,
          },
        },
      );
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to edit playlist metadata', e);
    }
  }

  /// 添加作品到播放列表
  Future<Map<String, dynamic>> addWorksToPlaylist({
    required String playlistId,
    required List<String> works,
  }) async {
    try {
      final response = await _dio.post(
        '/api/playlist/add-works-to-playlist',
        data: {
          'id': playlistId,
          'works': works,
        },
      );
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to add works to playlist', e);
    }
  }

  /// 从播放列表移除作品
  Future<Map<String, dynamic>> removeWorksFromPlaylist({
    required String playlistId,
    required List<int> works,
  }) async {
    try {
      final response = await _dio.post(
        '/api/playlist/remove-works-from-playlist',
        data: {
          'id': playlistId,
          'works': works,
        },
      );
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to remove works from playlist', e);
    }
  }

  /// 获取播放列表元数据
  Future<Map<String, dynamic>> getPlaylistMetadata(String playlistId) async {
    try {
      final response = await _dio.get(
        '/api/playlist/get-playlist-metadata',
        queryParameters: {'id': playlistId},
      );
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to get playlist metadata', e);
    }
  }

  /// 获取播放列表中的作品
  Future<Map<String, dynamic>> getPlaylistWorks({
    required String playlistId,
    int page = 1,
    int pageSize = 12,
  }) async {
    try {
      final response = await _dio.get(
        '/api/playlist/get-playlist-works',
        queryParameters: {
          'id': playlistId,
          'page': page,
          'pageSize': pageSize,
        },
      );
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to get playlist works', e);
    }
  }

  // Progress API
  Future<void> updateProgress(int workId, double progress) async {
    try {
      await _dio.put(
        '/api/progress/$workId',
        data: {'progress': progress},
      );
    } catch (e) {
      throw KikoeruApiException('Failed to update progress', e);
    }
  }

  Future<Map<String, dynamic>> getProgress(int workId) async {
    try {
      final response = await _dio.get('/api/progress/$workId');
      return response.data;
    } catch (e) {
      throw KikoeruApiException('Failed to get progress', e);
    }
  }

  // Download API
  String getDownloadUrl(String hash, String fileName) {
    return '$_host/api/media/download/$hash/$fileName';
  }

  String getStreamUrl(String hash, String fileName) {
    return '$_host/api/media/stream/$hash/$fileName';
  }

  String getCoverUrl(int workId) {
    return '$_host/api/cover/$workId';
  }

  // Cleanup
  void dispose() {
    _dio.close();
  }
}

// Provider
final kikoeruApiServiceProvider = Provider<KikoeruApiService>((ref) {
  return KikoeruApiService();
});

class KikoeruApiException implements Exception {
  final String message;
  final dynamic originalError;

  KikoeruApiException(this.message, this.originalError);

  @override
  String toString() => 'KikoeruApiException: $message';
}
