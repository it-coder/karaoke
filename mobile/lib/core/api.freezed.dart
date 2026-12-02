// GENERATED CODE - DO NOT MODIFY BY HAND
// coverage:ignore-file
// ignore_for_file: type=lint
// ignore_for_file: unused_element, deprecated_member_use, deprecated_member_use_from_same_package, use_function_type_syntax_for_parameters, unnecessary_const, avoid_init_to_null, invalid_override_different_default_values_named, prefer_expression_function_bodies, annotate_overrides, invalid_annotation_target, unnecessary_question_mark

part of 'api.dart';

// **************************************************************************
// FreezedGenerator
// **************************************************************************

// dart format off
T _$identity<T>(T value) => value;

/// @nodoc
mixin _$KaraokeError {
  @override
  bool operator ==(Object other) {
    return identical(this, other) || (other.runtimeType == runtimeType && other is KaraokeError);
  }

  @override
  int get hashCode => runtimeType.hashCode;

  @override
  String toString() {
    return 'KaraokeError()';
  }
}

/// @nodoc
class $KaraokeErrorCopyWith<$Res> {
  $KaraokeErrorCopyWith(KaraokeError _, $Res Function(KaraokeError) __);
}

/// Adds pattern-matching-related methods to [KaraokeError].
extension KaraokeErrorPatterns on KaraokeError {
  /// A variant of `map` that fallback to returning `orElse`.
  ///
  /// It is equivalent to doing:
  /// ```dart
  /// switch (sealedClass) {
  ///   case final Subclass value:
  ///     return ...;
  ///   case _:
  ///     return orElse();
  /// }
  /// ```

  @optionalTypeArgs
  TResult maybeMap<TResult extends Object?>({
    TResult Function(KaraokeError_InvalidHandle value)? invalidHandle,
    TResult Function(KaraokeError_Kpkg value)? kpkg,
    TResult Function(KaraokeError_Io value)? io,
    TResult Function(KaraokeError_Config value)? config,
    required TResult orElse(),
  }) {
    final _that = this;
    switch (_that) {
      case KaraokeError_InvalidHandle() when invalidHandle != null:
        return invalidHandle(_that);
      case KaraokeError_Kpkg() when kpkg != null:
        return kpkg(_that);
      case KaraokeError_Io() when io != null:
        return io(_that);
      case KaraokeError_Config() when config != null:
        return config(_that);
      case _:
        return orElse();
    }
  }

  /// A `switch`-like method, using callbacks.
  ///
  /// Callbacks receives the raw object, upcasted.
  /// It is equivalent to doing:
  /// ```dart
  /// switch (sealedClass) {
  ///   case final Subclass value:
  ///     return ...;
  ///   case final Subclass2 value:
  ///     return ...;
  /// }
  /// ```

  @optionalTypeArgs
  TResult map<TResult extends Object?>({
    required TResult Function(KaraokeError_InvalidHandle value) invalidHandle,
    required TResult Function(KaraokeError_Kpkg value) kpkg,
    required TResult Function(KaraokeError_Io value) io,
    required TResult Function(KaraokeError_Config value) config,
  }) {
    final _that = this;
    switch (_that) {
      case KaraokeError_InvalidHandle():
        return invalidHandle(_that);
      case KaraokeError_Kpkg():
        return kpkg(_that);
      case KaraokeError_Io():
        return io(_that);
      case KaraokeError_Config():
        return config(_that);
    }
  }

  /// A variant of `map` that fallback to returning `null`.
  ///
  /// It is equivalent to doing:
  /// ```dart
  /// switch (sealedClass) {
  ///   case final Subclass value:
  ///     return ...;
  ///   case _:
  ///     return null;
  /// }
  /// ```

  @optionalTypeArgs
  TResult? mapOrNull<TResult extends Object?>({
    TResult? Function(KaraokeError_InvalidHandle value)? invalidHandle,
    TResult? Function(KaraokeError_Kpkg value)? kpkg,
    TResult? Function(KaraokeError_Io value)? io,
    TResult? Function(KaraokeError_Config value)? config,
  }) {
    final _that = this;
    switch (_that) {
      case KaraokeError_InvalidHandle() when invalidHandle != null:
        return invalidHandle(_that);
      case KaraokeError_Kpkg() when kpkg != null:
        return kpkg(_that);
      case KaraokeError_Io() when io != null:
        return io(_that);
      case KaraokeError_Config() when config != null:
        return config(_that);
      case _:
        return null;
    }
  }

  /// A variant of `when` that fallback to an `orElse` callback.
  ///
  /// It is equivalent to doing:
  /// ```dart
  /// switch (sealedClass) {
  ///   case Subclass(:final field):
  ///     return ...;
  ///   case _:
  ///     return orElse();
  /// }
  /// ```

  @optionalTypeArgs
  TResult maybeWhen<TResult extends Object?>({
    TResult Function()? invalidHandle,
    TResult Function(String field0)? kpkg,
    TResult Function(String field0)? io,
    TResult Function(String field0)? config,
    required TResult orElse(),
  }) {
    final _that = this;
    switch (_that) {
      case KaraokeError_InvalidHandle() when invalidHandle != null:
        return invalidHandle();
      case KaraokeError_Kpkg() when kpkg != null:
        return kpkg(_that.field0);
      case KaraokeError_Io() when io != null:
        return io(_that.field0);
      case KaraokeError_Config() when config != null:
        return config(_that.field0);
      case _:
        return orElse();
    }
  }

  /// A `switch`-like method, using callbacks.
  ///
  /// As opposed to `map`, this offers destructuring.
  /// It is equivalent to doing:
  /// ```dart
  /// switch (sealedClass) {
  ///   case Subclass(:final field):
  ///     return ...;
  ///   case Subclass2(:final field2):
  ///     return ...;
  /// }
  /// ```

  @optionalTypeArgs
  TResult when<TResult extends Object?>({
    required TResult Function() invalidHandle,
    required TResult Function(String field0) kpkg,
    required TResult Function(String field0) io,
    required TResult Function(String field0) config,
  }) {
    final _that = this;
    switch (_that) {
      case KaraokeError_InvalidHandle():
        return invalidHandle();
      case KaraokeError_Kpkg():
        return kpkg(_that.field0);
      case KaraokeError_Io():
        return io(_that.field0);
      case KaraokeError_Config():
        return config(_that.field0);
    }
  }

  /// A variant of `when` that fallback to returning `null`
  ///
  /// It is equivalent to doing:
  /// ```dart
  /// switch (sealedClass) {
  ///   case Subclass(:final field):
  ///     return ...;
  ///   case _:
  ///     return null;
  /// }
  /// ```

  @optionalTypeArgs
  TResult? whenOrNull<TResult extends Object?>({
    TResult? Function()? invalidHandle,
    TResult? Function(String field0)? kpkg,
    TResult? Function(String field0)? io,
    TResult? Function(String field0)? config,
  }) {
    final _that = this;
    switch (_that) {
      case KaraokeError_InvalidHandle() when invalidHandle != null:
        return invalidHandle();
      case KaraokeError_Kpkg() when kpkg != null:
        return kpkg(_that.field0);
      case KaraokeError_Io() when io != null:
        return io(_that.field0);
      case KaraokeError_Config() when config != null:
        return config(_that.field0);
      case _:
        return null;
    }
  }
}

/// @nodoc

class KaraokeError_InvalidHandle extends KaraokeError {
  const KaraokeError_InvalidHandle() : super._();

  @override
  bool operator ==(Object other) {
    return identical(this, other) || (other.runtimeType == runtimeType && other is KaraokeError_InvalidHandle);
  }

  @override
  int get hashCode => runtimeType.hashCode;

  @override
  String toString() {
    return 'KaraokeError.invalidHandle()';
  }
}

/// @nodoc

class KaraokeError_Kpkg extends KaraokeError {
  const KaraokeError_Kpkg(this.field0) : super._();

  final String field0;

  /// Create a copy of KaraokeError
  /// with the given fields replaced by the non-null parameter values.
  @JsonKey(includeFromJson: false, includeToJson: false)
  @pragma('vm:prefer-inline')
  $KaraokeError_KpkgCopyWith<KaraokeError_Kpkg> get copyWith =>
      _$KaraokeError_KpkgCopyWithImpl<KaraokeError_Kpkg>(this, _$identity);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other.runtimeType == runtimeType &&
            other is KaraokeError_Kpkg &&
            (identical(other.field0, field0) || other.field0 == field0));
  }

  @override
  int get hashCode => Object.hash(runtimeType, field0);

  @override
  String toString() {
    return 'KaraokeError.kpkg(field0: $field0)';
  }
}

/// @nodoc
abstract mixin class $KaraokeError_KpkgCopyWith<$Res> implements $KaraokeErrorCopyWith<$Res> {
  factory $KaraokeError_KpkgCopyWith(KaraokeError_Kpkg value, $Res Function(KaraokeError_Kpkg) _then) =
      _$KaraokeError_KpkgCopyWithImpl;
  @useResult
  $Res call({String field0});
}

/// @nodoc
class _$KaraokeError_KpkgCopyWithImpl<$Res> implements $KaraokeError_KpkgCopyWith<$Res> {
  _$KaraokeError_KpkgCopyWithImpl(this._self, this._then);

  final KaraokeError_Kpkg _self;
  final $Res Function(KaraokeError_Kpkg) _then;

  /// Create a copy of KaraokeError
  /// with the given fields replaced by the non-null parameter values.
  @pragma('vm:prefer-inline')
  $Res call({
    Object? field0 = null,
  }) {
    return _then(KaraokeError_Kpkg(
      null == field0
          ? _self.field0
          : field0 // ignore: cast_nullable_to_non_nullable
              as String,
    ));
  }
}

/// @nodoc

class KaraokeError_Io extends KaraokeError {
  const KaraokeError_Io(this.field0) : super._();

  final String field0;

  /// Create a copy of KaraokeError
  /// with the given fields replaced by the non-null parameter values.
  @JsonKey(includeFromJson: false, includeToJson: false)
  @pragma('vm:prefer-inline')
  $KaraokeError_IoCopyWith<KaraokeError_Io> get copyWith =>
      _$KaraokeError_IoCopyWithImpl<KaraokeError_Io>(this, _$identity);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other.runtimeType == runtimeType &&
            other is KaraokeError_Io &&
            (identical(other.field0, field0) || other.field0 == field0));
  }

  @override
  int get hashCode => Object.hash(runtimeType, field0);

  @override
  String toString() {
    return 'KaraokeError.io(field0: $field0)';
  }
}

/// @nodoc
abstract mixin class $KaraokeError_IoCopyWith<$Res> implements $KaraokeErrorCopyWith<$Res> {
  factory $KaraokeError_IoCopyWith(KaraokeError_Io value, $Res Function(KaraokeError_Io) _then) =
      _$KaraokeError_IoCopyWithImpl;
  @useResult
  $Res call({String field0});
}

/// @nodoc
class _$KaraokeError_IoCopyWithImpl<$Res> implements $KaraokeError_IoCopyWith<$Res> {
  _$KaraokeError_IoCopyWithImpl(this._self, this._then);

  final KaraokeError_Io _self;
  final $Res Function(KaraokeError_Io) _then;

  /// Create a copy of KaraokeError
  /// with the given fields replaced by the non-null parameter values.
  @pragma('vm:prefer-inline')
  $Res call({
    Object? field0 = null,
  }) {
    return _then(KaraokeError_Io(
      null == field0
          ? _self.field0
          : field0 // ignore: cast_nullable_to_non_nullable
              as String,
    ));
  }
}

/// @nodoc

class KaraokeError_Config extends KaraokeError {
  const KaraokeError_Config(this.field0) : super._();

  final String field0;

  /// Create a copy of KaraokeError
  /// with the given fields replaced by the non-null parameter values.
  @JsonKey(includeFromJson: false, includeToJson: false)
  @pragma('vm:prefer-inline')
  $KaraokeError_ConfigCopyWith<KaraokeError_Config> get copyWith =>
      _$KaraokeError_ConfigCopyWithImpl<KaraokeError_Config>(this, _$identity);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other.runtimeType == runtimeType &&
            other is KaraokeError_Config &&
            (identical(other.field0, field0) || other.field0 == field0));
  }

  @override
  int get hashCode => Object.hash(runtimeType, field0);

  @override
  String toString() {
    return 'KaraokeError.config(field0: $field0)';
  }
}

/// @nodoc
abstract mixin class $KaraokeError_ConfigCopyWith<$Res> implements $KaraokeErrorCopyWith<$Res> {
  factory $KaraokeError_ConfigCopyWith(KaraokeError_Config value, $Res Function(KaraokeError_Config) _then) =
      _$KaraokeError_ConfigCopyWithImpl;
  @useResult
  $Res call({String field0});
}

/// @nodoc
class _$KaraokeError_ConfigCopyWithImpl<$Res> implements $KaraokeError_ConfigCopyWith<$Res> {
  _$KaraokeError_ConfigCopyWithImpl(this._self, this._then);

  final KaraokeError_Config _self;
  final $Res Function(KaraokeError_Config) _then;

  /// Create a copy of KaraokeError
  /// with the given fields replaced by the non-null parameter values.
  @pragma('vm:prefer-inline')
  $Res call({
    Object? field0 = null,
  }) {
    return _then(KaraokeError_Config(
      null == field0
          ? _self.field0
          : field0 // ignore: cast_nullable_to_non_nullable
              as String,
    ));
  }
}

// dart format on
