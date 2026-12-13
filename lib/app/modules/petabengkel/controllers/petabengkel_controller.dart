import 'dart:async';
import 'package:dio/dio.dart';
import 'package:get/get.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:geolocator/geolocator.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import '../../../services/location_service.dart';
import '../../../services/connectivity_service.dart';

class _RouteStep {
  final double endDistanceMeters;
  final String instruction;

  const _RouteStep({
    required this.endDistanceMeters,
    required this.instruction,
  });
}

class WorkshopModel {
  final int? id;
  final String title;
  final String category;
  final String address;
  final String phone;
  final double rating;
  final int reviewCount;
  final double latitude;
  final double longitude;
  final String imageUrl;
  final String googleMapsUrl;
  final String openingHours;

  double distanceKm; // Hapus kata 'final' agar bisa dikalkulasi ulang

  String get name => title;

  WorkshopModel({
    this.id,
    required this.title,
    required this.category,
    required this.address,
    required this.phone,
    required this.rating,
    required this.reviewCount,
    required this.latitude,
    required this.longitude,
    required this.imageUrl,
    required this.googleMapsUrl,
    required this.openingHours,
    this.distanceKm = 0.0,
  });

  factory WorkshopModel.fromJson(Map<String, dynamic> json) {
    return WorkshopModel(
      id: json['id'],
      title: json['title'] ?? '',
      category: json['category'] ?? '',
      address: json['address'] ?? '',
      phone: (json['phone'] ?? '').toString().trim(),
      rating: (json['total_score'] ?? 0).toDouble(),
      reviewCount: json['review_count'] ?? 0,
      latitude: (json['latitude'] ?? 0).toDouble(),
      longitude: (json['longitude'] ?? 0).toDouble(),
      openingHours: json['opening_hours'] ?? '-',
      googleMapsUrl: json['google_maps_url'] ?? '',
      imageUrl: json['image_url'] ?? '',
      distanceKm: (json['distance_km'] ?? 0).toDouble(),
    );
  }
}

class PetabengkelController extends GetxController
    with WidgetsBindingObserver, GetTickerProviderStateMixin {
  final Dio dio = Dio();
  final baseUrl = dotenv.env['PUBLIC_API_BASE_URL'];

  final MapController mapController = MapController();
  AnimationController? _animController;

  final workshops = <WorkshopModel>[].obs;
  final selectedWorkshop = Rxn<WorkshopModel>();

  final markers = <Marker>[].obs;
  final userLocation = Rxn<LatLng>();
  final RxList<LatLng> routePoints = <LatLng>[].obs;
  final RxBool isLoadingRoute = false.obs;
  final RxBool isNavigating = false.obs;
  final RxDouble remainingDistanceMeters = 0.0.obs;
  final RxInt remainingDurationMinutes = 0.obs;
  final RxDouble currentSpeedKmh = 0.0.obs;
  final RxDouble currentHeading = 0.0.obs;
  final RxString nextInstruction = ''.obs;
  final RxString nextStepDistance = ''.obs;

  // State Baru untuk UI
  final showBottomSheet = false.obs;
  final sheetExtent = 0.2.obs;
  final isSearchActive = false.obs;
  final isLoadingSheet = false.obs;

  final searchController = TextEditingController();
  final filteredWorkshops = <WorkshopModel>[].obs;
  final isSearchingSuggestions = false.obs;
  final hasSearchText = false.obs;
  final isLoading = false.obs;
  Timer? _searchDebounce;
  int _searchRequestVersion = 0;
  bool _isMapReady = false;
  bool _hasCenteredOnUser = false;

  final searchSuggestions = <WorkshopModel>[].obs;
  final showSuggestions = false.obs;
  int? _pendingWorkshopId;

  final currentZoom = 13.0.obs;

  // Status Lokasi & Izin
  var isPermissionGranted = true.obs;
  var isGpsEnabled = true.obs;
  var isGpsDismissed = false.obs;

  StreamSubscription<ServiceStatus>? _serviceStatusSubscription;
  StreamSubscription<Position>? _navStreamSub;
  CancelToken? _routeRequestToken;
  WorkshopModel? _routeDestination;
  final List<double> _routeCumulativeDistances = [];
  final List<_RouteStep> _routeSteps = [];
  double _routeDistanceMeters = 0;
  double _routeDurationSeconds = 0;
  double _navigationProgressMeters = 0;
  bool _isStartingNavigation = false;
  bool _isControllerClosing = false;

  List<WorkshopModel> get otherWorkshops {
    if (selectedWorkshop.value == null) return [];
    return workshops.where((e) => e.id != selectedWorkshop.value!.id).toList();
  }

  @override
  void onInit() {
    super.onInit();
    WidgetsBinding.instance.addObserver(this);
    _pendingWorkshopId = _workshopIdFromArguments(Get.arguments);

    _serviceStatusSubscription = LocationService.getServiceStatusStream()
        .listen((status) {
          if (status == ServiceStatus.enabled) {
            isGpsEnabled.value = true;
            loadMapData();
          } else {
            isGpsEnabled.value = false;
          }
        });

    loadMapData();
  }

  @override
  void onClose() {
    _isControllerClosing = true;
    WidgetsBinding.instance.removeObserver(this);
    _serviceStatusSubscription?.cancel();
    _routeRequestToken?.cancel('Peta bengkel ditutup.');
    _routeRequestToken = null;
    unawaited(_navStreamSub?.cancel());
    _navStreamSub = null;
    isNavigating.value = false;
    isLoadingRoute.value = false;
    routePoints.clear();
    _searchDebounce?.cancel();
    _animController?.dispose();
    searchController.dispose();
    super.onClose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      checkAndReload();
    }
  }

  void dismissGpsDialog() {
    isGpsDismissed.value = true;
  }

  void animatedMapMove(LatLng destLocation, double destZoom) {
    if (!_isMapReady) return;
    _animController?.dispose();

    _animController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1000),
    );

    final latTween = Tween<double>(
      begin: mapController.camera.center.latitude,
      end: destLocation.latitude,
    );
    final lngTween = Tween<double>(
      begin: mapController.camera.center.longitude,
      end: destLocation.longitude,
    );
    final zoomTween = Tween<double>(
      begin: mapController.camera.zoom,
      end: destZoom,
    );

    final animation = CurvedAnimation(
      parent: _animController!,
      curve: Curves.fastOutSlowIn,
    );

    _animController!.addListener(() {
      mapController.move(
        LatLng(latTween.evaluate(animation), lngTween.evaluate(animation)),
        zoomTween.evaluate(animation),
      );
    });

    _animController!.forward();
  }

  void onMapReady() {
    _isMapReady = true;
    _centerMapOnUserIfNeeded();
    _openPendingWorkshopIfReady();
  }

  int? _workshopIdFromArguments(dynamic arguments) {
    if (arguments is! Map) return null;
    final id = arguments['workshop_id'];
    if (id is int) return id;
    return int.tryParse(id?.toString() ?? '');
  }

  void _openPendingWorkshopIfReady() {
    final workshopId = _pendingWorkshopId;
    if (!_isMapReady || workshopId == null) return;

    for (final workshop in workshops) {
      if (workshop.id == workshopId) {
        _pendingWorkshopId = null;
        onSelectSuggestion(workshop);
        return;
      }
    }
  }

  void _centerMapOnUserIfNeeded() {
    final location = userLocation.value;
    if (!_isMapReady || _hasCenteredOnUser || location == null) return;
    mapController.move(location, 14.0);
    _hasCenteredOnUser = true;
  }

  void updateMapState(MapCamera camera) {
    currentZoom.value = camera.zoom;
  }

  Future<void> checkAndReload() async {
    final prevPermission = isPermissionGranted.value;
    final prevGps = isGpsEnabled.value;

    final permissionGranted =
        await LocationService.isLocationPermissionGranted();
    isPermissionGranted.value = permissionGranted;

    final serviceEnabled = await LocationService.isLocationServiceEnabled();
    isGpsEnabled.value = serviceEnabled;

    final wasRestricted = !prevPermission || !prevGps;
    final isNowReady = permissionGranted && serviceEnabled;

    if (isNowReady && (wasRestricted || workshops.isEmpty)) {
      if (!isLoading.value) {
        await loadMapData();
      }
    }
  }

  Future<void> requestLocationPermission() async {
    LocationPermission permission = await Geolocator.requestPermission();
    if (permission == LocationPermission.always ||
        permission == LocationPermission.whileInUse) {
      isPermissionGranted.value = true;
      final serviceEnabled = await LocationService.isLocationServiceEnabled();
      isGpsEnabled.value = serviceEnabled;
      if (serviceEnabled) {
        await loadMapData();
      }
    } else if (permission == LocationPermission.deniedForever) {
      await LocationService.openAppSettings();
    }
  }

  Future<void> openGpsSettings() async {
    await LocationService.openLocationSettings();
  }

  Future<void> loadMapData() async {
    try {
      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }

      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        isPermissionGranted.value = false;
        return;
      } else {
        isPermissionGranted.value = true;
      }

      bool serviceEnabled = await LocationService.isLocationServiceEnabled();
      isGpsEnabled.value = serviceEnabled;
      if (!serviceEnabled) return;

      isLoading.value = true;
      Position position = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
        ),
      );
      userLocation.value = LatLng(position.latitude, position.longitude);
      _centerMapOnUserIfNeeded();

      await getWorkshops();
    } catch (e) {
      ConnectivityService.handleNetworkError(e);
    } finally {
      isLoading.value = false;
    }
  }

  void onSearchChanged(String keyword) {
    final query = keyword.trim();
    _searchDebounce?.cancel();
    final requestVersion = ++_searchRequestVersion;

    if (query.isEmpty) {
      isSearchActive.value = false;
      hasSearchText.value = false;
      isSearchingSuggestions.value = false;
      showSuggestions.value = false;
      searchSuggestions.clear();
      filteredWorkshops.clear();
      selectedWorkshop.value = null;
      showBottomSheet.value = false;
      _updateMarkers();
      return;
    }

    showSuggestions.value = true;
    isSearchActive.value = true;
    hasSearchText.value = true;
    isSearchingSuggestions.value = true;
    searchSuggestions.clear();
    filteredWorkshops.clear();
    selectedWorkshop.value = null;
    showBottomSheet.value = false;
    _updateMarkers();

    _searchDebounce = Timer(const Duration(milliseconds: 300), () async {
      try {
        final results = await _searchWorkshops(query);
        if (requestVersion != _searchRequestVersion ||
            searchController.text.trim() != query) {
          return;
        }

        searchSuggestions.assignAll(results);
        isSearchingSuggestions.value = false;
      } catch (e) {
        if (requestVersion != _searchRequestVersion) return;
        isSearchingSuggestions.value = false;
        if (!ConnectivityService.handleNetworkError(e)) {
          Get.snackbar(
            'Pencarian bengkel gagal',
            'Tidak dapat memuat hasil pencarian. Silakan coba lagi.',
            snackPosition: SnackPosition.BOTTOM,
          );
        }
      }
    });
  }

  Future<void> onSubmitSearch(String keyword) async {
    final query = keyword.trim();
    _searchDebounce?.cancel();
    final requestVersion = ++_searchRequestVersion;

    // Tutup keyboard
    FocusManager.instance.primaryFocus?.unfocus();

    if (query.isEmpty) {
      isSearchActive.value = false;
      hasSearchText.value = false;
      isSearchingSuggestions.value = false;
      showSuggestions.value = false;
      filteredWorkshops.clear();
      selectedWorkshop.value = null;
      showBottomSheet.value = false;
      _updateMarkers();
      return;
    }

    isSearchActive.value = true;
    hasSearchText.value = true;
    isSearchingSuggestions.value = true;
    showSuggestions.value = true;
    searchSuggestions.clear();
    filteredWorkshops.clear();
    selectedWorkshop.value = null;
    showBottomSheet.value = false;
    _updateMarkers();

    List<WorkshopModel> results;
    try {
      results = await _searchWorkshops(query);
    } catch (e) {
      if (requestVersion != _searchRequestVersion) return;
      isSearchingSuggestions.value = false;
      if (!ConnectivityService.handleNetworkError(e)) {
        Get.snackbar(
          'Pencarian bengkel gagal',
          'Tidak dapat memuat hasil pencarian. Silakan coba lagi.',
          snackPosition: SnackPosition.BOTTOM,
        );
      }
      return;
    }
    if (requestVersion != _searchRequestVersion ||
        searchController.text.trim() != query) {
      return;
    }

    isSearchingSuggestions.value = false;
    searchSuggestions.assignAll(results);

    if (results.isEmpty) {
      showSuggestions.value = false;
      return; // UI akan menampilkan empty state
    }

    if (results.length == 1) {
      onSelectSuggestion(results.first);
    }
  }

  Future<List<WorkshopModel>> _searchWorkshops(String query) async {
    final queryParameters = <String, dynamic>{'keyword': query};
    final location = userLocation.value;
    if (location != null) {
      queryParameters.addAll({
        'lat': location.latitude,
        'lng': location.longitude,
      });
    }

    final response = await dio.get(
      "$baseUrl/api/workshop/search",
      queryParameters: queryParameters,
    );
    final responseData = response.data;
    final rawWorkshops = responseData is Map ? responseData['data'] : null;
    if (rawWorkshops is! List) {
      throw const FormatException('Respons pencarian bengkel tidak valid.');
    }

    final results = rawWorkshops
        .whereType<Map>()
        .map(
          (item) => _calculateDistanceIfNeeded(
            WorkshopModel.fromJson(Map<String, dynamic>.from(item)),
          ),
        )
        .where(
          (workshop) =>
              workshop.latitude >= -90 &&
              workshop.latitude <= 90 &&
              workshop.longitude >= -180 &&
              workshop.longitude <= 180,
        )
        .toList();
    results.sort((a, b) => a.distanceKm.compareTo(b.distanceKm));
    return results;
  }

  WorkshopModel _calculateDistanceIfNeeded(WorkshopModel workshop) {
    if (userLocation.value != null && workshop.distanceKm == 0) {
      final distanceMeter = const Distance().as(
        LengthUnit.Meter,
        userLocation.value!,
        LatLng(workshop.latitude, workshop.longitude),
      );
      workshop.distanceKm = distanceMeter / 1000.0;
    }
    return workshop;
  }

  void onSelectSuggestion(WorkshopModel workshop) {
    _searchDebounce?.cancel();
    _searchRequestVersion++;
    showSuggestions.value = false;
    isSearchActive.value = false;
    isSearchingSuggestions.value = false;
    hasSearchText.value = true;
    FocusManager.instance.primaryFocus?.unfocus();
    searchController.text = workshop.title;

    filteredWorkshops.assignAll([workshop]);
    _updateMarkers();
    animatedMapMove(LatLng(workshop.latitude, workshop.longitude), 17.0);
    getWorkshopDetail(workshop.id!);
  }

  Future<void> getWorkshops() async {
    if (userLocation.value == null) return;
    try {
      final response = await dio.get(
        "$baseUrl/api/workshop/nearest",
        queryParameters: {
          "lat": userLocation.value!.latitude,
          "lng": userLocation.value!.longitude,
          "limit": 100,
        },
      );

      final data = (response.data["data"] as List).map((e) {
        var workshop = WorkshopModel.fromJson(e);
        if (workshop.distanceKm == 0 && userLocation.value != null) {
          final distanceMeter = const Distance().as(
            LengthUnit.Meter,
            userLocation.value!,
            LatLng(workshop.latitude, workshop.longitude),
          );
          workshop.distanceKm = distanceMeter / 1000.0;
        }
        return workshop;
      }).toList();

      data.sort((a, b) => a.distanceKm.compareTo(b.distanceKm));
      workshops.assignAll(data);
      filteredWorkshops.clear(); // Bersihkan filter saat reset data awal
      _updateMarkers();

      animatedMapMove(userLocation.value!, 14.0);
      _openPendingWorkshopIfReady();
    } catch (e) {
      ConnectivityService.handleNetworkError(e);
    }
  }

  Future<void> getWorkshopDetail(int id) async {
    if (_routeDestination?.id != id) {
      if (isNavigating.value) {
        await stopNavigation();
      }
      _clearRoute();
    }

    isLoadingSheet.value = true;
    showBottomSheet.value = true;
    try {
      final response = await dio.get("$baseUrl/api/workshop/petaDetail/$id");
      final body = response.data is Map ? response.data : <String, dynamic>{};
      final rawWorkshop = body['data'] is Map ? body['data'] : response.data;
      var detailWorkshop = WorkshopModel.fromJson(
        Map<String, dynamic>.from(rawWorkshop as Map),
      );

      WorkshopModel? existingWorkshop;
      for (final workshop in [...filteredWorkshops, ...workshops]) {
        if (workshop.id == id) {
          existingWorkshop = workshop;
          break;
        }
      }
      detailWorkshop.distanceKm =
          existingWorkshop?.distanceKm ??
          _calculateDistanceIfNeeded(detailWorkshop).distanceKm;

      selectedWorkshop.value = detailWorkshop;
      sheetExtent.value = 0.2;
    } catch (e) {
      ConnectivityService.handleNetworkError(e);
    } finally {
      isLoadingSheet.value = false;
    }
  }

  Future<void> fetchRouteToWorkshop(WorkshopModel workshop) async {
    if (_isControllerClosing || isLoadingRoute.value) return;

    final destination = LatLng(workshop.latitude, workshop.longitude);
    if (!_isValidCoordinate(destination) ||
        (destination.latitude == 0 && destination.longitude == 0)) {
      Get.snackbar(
        'Koordinat bengkel tidak valid',
        'Rute tidak dapat dibuat karena lokasi bengkel belum tersedia.',
        snackPosition: SnackPosition.BOTTOM,
      );
      return;
    }

    final origin = userLocation.value;
    if (origin == null || !_isValidCoordinate(origin)) {
      Get.snackbar(
        'Lokasi belum tersedia',
        'Pastikan izin lokasi dan GPS aktif, lalu coba lagi.',
        snackPosition: SnackPosition.BOTTOM,
      );
      return;
    }

    if (isNavigating.value) {
      await stopNavigation();
    }
    if (_isControllerClosing) return;

    isLoadingRoute.value = true;
    _clearRoute();
    final requestToken = CancelToken();
    _routeRequestToken = requestToken;
    try {
      final response = await dio.get(
        'https://router.project-osrm.org/route/v1/driving/'
        '${origin.longitude},${origin.latitude};'
        '${destination.longitude},${destination.latitude}',
        queryParameters: {
          'overview': 'full',
          'geometries': 'geojson',
          'steps': 'true',
        },
        options: Options(
          connectTimeout: const Duration(seconds: 10),
          receiveTimeout: const Duration(seconds: 20),
        ),
        cancelToken: requestToken,
      );
      if (_isControllerClosing) return;

      final body = response.data;
      final routes = body is Map ? body['routes'] : null;
      if (body is! Map ||
          body['code'] != 'Ok' ||
          routes is! List ||
          routes.isEmpty ||
          routes.first is! Map) {
        throw const FormatException(
          'OSRM tidak mengembalikan rute yang valid.',
        );
      }

      final route = Map<String, dynamic>.from(routes.first as Map);
      final geometry = route['geometry'];
      final coordinates = geometry is Map ? geometry['coordinates'] : null;
      if (coordinates is! List) {
        throw const FormatException('Geometri rute OSRM tidak valid.');
      }

      final points = <LatLng>[];
      for (final coordinate in coordinates) {
        if (coordinate is! List ||
            coordinate.length < 2 ||
            coordinate[0] is! num ||
            coordinate[1] is! num) {
          continue;
        }
        final point = LatLng(
          (coordinate[1] as num).toDouble(),
          (coordinate[0] as num).toDouble(),
        );
        if (_isValidCoordinate(point)) points.add(point);
      }
      if (points.length < 2) {
        throw const FormatException(
          'Rute OSRM tidak memiliki titik yang cukup.',
        );
      }

      final distance = route['distance'];
      final duration = route['duration'];
      if (distance is! num || duration is! num) {
        throw const FormatException('Jarak atau durasi rute OSRM tidak valid.');
      }

      _routeDistanceMeters = distance.toDouble();
      _routeDurationSeconds = duration.toDouble();
      _navigationProgressMeters = 0;
      _routeCumulativeDistances
        ..clear()
        ..add(0);
      for (var index = 1; index < points.length; index++) {
        _routeCumulativeDistances.add(
          _routeCumulativeDistances[index - 1] +
              const Distance().as(
                LengthUnit.Meter,
                points[index - 1],
                points[index],
              ),
        );
      }

      final legs = route['legs'];
      final steps = legs is List && legs.isNotEmpty && legs.first is Map
          ? (legs.first as Map)['steps']
          : null;
      if (steps is List) {
        var stepEndDistance = 0.0;
        for (final rawStep in steps) {
          if (rawStep is! Map) continue;
          final step = Map<String, dynamic>.from(rawStep);
          final stepDistance = step['distance'];
          if (stepDistance is! num) continue;
          stepEndDistance += stepDistance.toDouble();
          _routeSteps.add(
            _RouteStep(
              endDistanceMeters: stepEndDistance,
              instruction: _instructionForStep(step),
            ),
          );
        }
      }

      routePoints.assignAll(points);
      _routeDestination = workshop;
      remainingDistanceMeters.value = _routeDistanceMeters;
      remainingDurationMinutes.value = (_routeDurationSeconds / 60).ceil();
      _updateNextInstruction(0);
      if (_isMapReady) {
        mapController.fitCamera(
          CameraFit.coordinates(
            coordinates: points,
            padding: const EdgeInsets.all(48),
          ),
        );
      }
    } catch (error) {
      if (!_isControllerClosing &&
          !(error is DioException && CancelToken.isCancel(error)) &&
          !ConnectivityService.handleNetworkError(error)) {
        Get.snackbar(
          'Rute tidak dapat dimuat',
          'Gagal mengambil rute dari OSRM. Silakan coba lagi.',
          snackPosition: SnackPosition.BOTTOM,
        );
      }
    } finally {
      if (identical(_routeRequestToken, requestToken)) {
        _routeRequestToken = null;
      }
      isLoadingRoute.value = false;
    }
  }

  Future<void> startLiveNavigation() async {
    if (_isControllerClosing || isNavigating.value || _isStartingNavigation) {
      return;
    }

    if (routePoints.isEmpty || _routeDestination == null) {
      Get.snackbar(
        'Rute belum tersedia',
        'Pilih Petunjuk Jalan sebelum memulai navigasi.',
        snackPosition: SnackPosition.BOTTOM,
      );
      return;
    }

    _isStartingNavigation = true;
    try {
      final permission = await Geolocator.checkPermission();
      if (_isControllerClosing) return;
      if (permission != LocationPermission.always &&
          permission != LocationPermission.whileInUse) {
        Get.snackbar(
          'Izin lokasi diperlukan',
          'Izinkan akses lokasi untuk memulai navigasi.',
          snackPosition: SnackPosition.BOTTOM,
        );
        return;
      }
      final isLocationServiceEnabled =
          await Geolocator.isLocationServiceEnabled();
      if (_isControllerClosing) return;
      if (!isLocationServiceEnabled) {
        Get.snackbar(
          'GPS tidak aktif',
          'Aktifkan layanan lokasi untuk memulai navigasi.',
          snackPosition: SnackPosition.BOTTOM,
        );
        return;
      }

      await stopNavigation();
      if (_isControllerClosing) return;

      isNavigating.value = true;
      _navStreamSub =
          Geolocator.getPositionStream(
            locationSettings: const LocationSettings(
              accuracy: LocationAccuracy.bestForNavigation,
              distanceFilter: 5,
            ),
          ).listen(
            (position) {
              if (_isControllerClosing || !isNavigating.value) return;
              _handleNavigationPosition(position);
            },
            onError: (Object _) {
              if (_isControllerClosing) return;
              unawaited(stopNavigation());
              Get.snackbar(
                'Pembaruan lokasi gagal',
                'Navigasi live dihentikan karena lokasi tidak dapat diperbarui.',
                snackPosition: SnackPosition.BOTTOM,
              );
            },
            onDone: () {
              isNavigating.value = false;
              _navStreamSub = null;
            },
          );
    } finally {
      _isStartingNavigation = false;
    }
  }

  Future<void> stopNavigation() async {
    if (_isControllerClosing) {
      unawaited(_navStreamSub?.cancel());
      _navStreamSub = null;
      isNavigating.value = false;
      return;
    }
    await _navStreamSub?.cancel();
    _navStreamSub = null;
    isNavigating.value = false;
  }

  void _handleNavigationPosition(Position position) {
    if (_isControllerClosing || !isNavigating.value || routePoints.isEmpty) {
      return;
    }

    final location = LatLng(position.latitude, position.longitude);
    if (!_isValidCoordinate(location)) return;

    userLocation.value = location;
    currentHeading.value = position.heading;
    currentSpeedKmh.value = (position.speed * 3.6).clamp(0, 150).toDouble();

    var closestPointIndex = 0;
    var closestDistanceMeters = double.infinity;
    for (var index = 0; index < routePoints.length; index++) {
      final distanceMeters = const Distance().as(
        LengthUnit.Meter,
        location,
        routePoints[index],
      );
      if (distanceMeters < closestDistanceMeters) {
        closestDistanceMeters = distanceMeters;
        closestPointIndex = index;
      }
    }

    if (_routeCumulativeDistances.isNotEmpty) {
      final routeProgress = _routeCumulativeDistances[closestPointIndex];
      if (routeProgress > _navigationProgressMeters) {
        _navigationProgressMeters = routeProgress;
      }
      if (_navigationProgressMeters > _routeDistanceMeters) {
        _navigationProgressMeters = _routeDistanceMeters;
      }
      remainingDistanceMeters.value =
          (_routeDistanceMeters - _navigationProgressMeters)
              .clamp(0, _routeDistanceMeters)
              .toDouble();
      final remainingSeconds = _routeDistanceMeters == 0
          ? 0.0
          : _routeDurationSeconds *
                (remainingDistanceMeters.value / _routeDistanceMeters);
      remainingDurationMinutes.value = (remainingSeconds / 60).ceil();
      _updateNextInstruction(_navigationProgressMeters);
    }

    if (_isMapReady) {
      mapController.move(location, mapController.camera.zoom);
    }
  }

  void _updateNextInstruction(double progressMeters) {
    if (_routeSteps.isEmpty) {
      nextInstruction.value = 'Ikuti rute';
      final distanceMeters = (_routeDistanceMeters - progressMeters).clamp(
        0,
        double.infinity,
      );
      nextStepDistance.value = distanceMeters >= 1000
          ? '${(distanceMeters / 1000).toStringAsFixed(1)} km'
          : '${distanceMeters.round()} m';
      return;
    }

    final nextStep = _routeSteps.cast<_RouteStep?>().firstWhere(
      (step) => step!.endDistanceMeters > progressMeters,
      orElse: () => null,
    );
    if (nextStep == null) {
      nextInstruction.value = 'Anda telah tiba di tujuan';
      nextStepDistance.value = '0 m';
      return;
    }

    nextInstruction.value = nextStep.instruction;
    final distanceMeters = (nextStep.endDistanceMeters - progressMeters).clamp(
      0,
      double.infinity,
    );
    nextStepDistance.value = distanceMeters >= 1000
        ? '${(distanceMeters / 1000).toStringAsFixed(1)} km'
        : '${distanceMeters.round()} m';
  }

  String _instructionForStep(Map<String, dynamic> step) {
    final maneuver = step['maneuver'];
    final maneuverType = maneuver is Map ? maneuver['type']?.toString() : null;
    final modifier = maneuver is Map ? maneuver['modifier']?.toString() : null;
    final roadName = step['name']?.toString().trim() ?? '';

    final instruction = switch (maneuverType) {
      'depart' => 'Mulai perjalanan',
      'arrive' => 'Anda telah tiba di tujuan',
      'turn' => switch (modifier) {
        'left' || 'slight left' || 'sharp left' => 'Belok kiri',
        'right' || 'slight right' || 'sharp right' => 'Belok kanan',
        'uturn' => 'Putar balik',
        _ => 'Lanjutkan perjalanan',
      },
      'roundabout' || 'rotary' => 'Masuk bundaran',
      'merge' => 'Bergabung ke jalan',
      'fork' => switch (modifier) {
        'left' || 'slight left' || 'sharp left' => 'Ambil cabang kiri',
        'right' || 'slight right' || 'sharp right' => 'Ambil cabang kanan',
        _ => 'Ikuti cabang jalan',
      },
      _ => 'Lanjutkan perjalanan',
    };

    return roadName.isEmpty ? instruction : '$instruction ke $roadName';
  }

  bool _isValidCoordinate(LatLng coordinate) =>
      coordinate.latitude.isFinite &&
      coordinate.longitude.isFinite &&
      coordinate.latitude >= -90 &&
      coordinate.latitude <= 90 &&
      coordinate.longitude >= -180 &&
      coordinate.longitude <= 180;

  void _clearRoute() {
    routePoints.clear();
    _routeDestination = null;
    _routeSteps.clear();
    _routeCumulativeDistances.clear();
    _routeDistanceMeters = 0;
    _routeDurationSeconds = 0;
    _navigationProgressMeters = 0;
    remainingDistanceMeters.value = 0;
    remainingDurationMinutes.value = 0;
    nextInstruction.value = '';
    nextStepDistance.value = '';
  }

  void _updateMarkers() {
    final allWorkshops = <int, WorkshopModel>{};

    // Base 100 rekomendasi
    for (var w in workshops) {
      allWorkshops[w.id!] = w;
    }

    // Jika ada pencarian, tambahkan hasil search agar selalu terender
    final hasActiveSearch = filteredWorkshops.isNotEmpty;
    if (hasActiveSearch) {
      for (var w in filteredWorkshops) {
        allWorkshops[w.id!] = w;
      }
    }

    markers.assignAll(
      allWorkshops.values.map((w) {
        // Tampilkan label nama JIKA map sedang dalam mode search (dan marker adalah hasil search)
        // ATAU map di-zoom sangat dalam (>=16)
        bool isSearchResult =
            hasActiveSearch && filteredWorkshops.any((fw) => fw.id == w.id);
        bool showLabel =
            isSearchResult || (!hasActiveSearch && currentZoom.value >= 16.0);

        return Marker(
          point: LatLng(w.latitude, w.longitude),
          width: 150,
          height: 85,
          alignment: Alignment.center,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {
              animatedMapMove(LatLng(w.latitude, w.longitude), 16.5);
              getWorkshopDetail(w.id!);
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (showLabel)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    margin: const EdgeInsets.only(bottom: 2),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: Colors.grey.shade300),
                      boxShadow: const [
                        BoxShadow(
                          color: Colors.black12,
                          blurRadius: 4,
                          offset: Offset(0, 2),
                        ),
                      ],
                    ),
                    child: Text(
                      w.title,
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                        color: Colors.black87,
                      ),
                      textAlign: TextAlign.center,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                const Icon(Icons.location_on, color: Colors.red, size: 40),
              ],
            ),
          ),
        );
      }).toList(),
    );
  }
}
