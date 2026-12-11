// GENERATED CODE - DO NOT MODIFY BY HAND
// coverage:ignore-file
// ignore_for_file: type=lint, type=warning, deprecated_member_use, deprecated_member_use_from_same_package
// ignore_for_file: unused_element, deprecated_member_use, deprecated_member_use_from_same_package, use_function_type_syntax_for_parameters, unnecessary_const, avoid_init_to_null, invalid_override_different_default_values_named, prefer_expression_function_bodies, annotate_overrides, invalid_annotation_target, unnecessary_question_mark

part of 'api.dart';

// **************************************************************************
// FreezedGenerator
// **************************************************************************

// GENERATED CODE - DO NOT MODIFY BY HAND
// dart format off
T _$identity<T>(T value) => value;

/// @nodoc
mixin _$FfiError {
  Object get field0;

  @override
  bool operator ==(Object other) {
    final _this = this as FfiError;
    return identical(this, other) ||
        (other.runtimeType == runtimeType &&
            other is FfiError &&
            const DeepCollectionEquality().equals(other.field0, _this.field0));
  }

  @override
  int get hashCode {
    final _this = this as FfiError;
    return Object.hash(
        runtimeType, const DeepCollectionEquality().hash(_this.field0));
  }

  @override
  String toString() {
    final _this = this as FfiError;
    return 'FfiError(field0: ${_this.field0})';
  }
}

/// @nodoc
class $FfiErrorCopyWith<$Res> {
  $FfiErrorCopyWith(FfiError _, $Res Function(FfiError) __);
}

/// Adds pattern-matching-related methods to [FfiError].
extension FfiErrorPatterns on FfiError {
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
    TResult Function(FfiError_UnknownHandle value)? unknownHandle,
    TResult Function(FfiError_NotAGraph value)? notAGraph,
    TResult Function(FfiError_NotADem value)? notADem,
    TResult Function(FfiError_InvalidInput value)? invalidInput,
    TResult Function(FfiError_Core value)? core,
    TResult Function(FfiError_TooManyResources value)? tooManyResources,
    required TResult orElse(),
  }) {
    final _that = this;
    switch (_that) {
      case FfiError_UnknownHandle() when unknownHandle != null:
        return unknownHandle(_that);
      case FfiError_NotAGraph() when notAGraph != null:
        return notAGraph(_that);
      case FfiError_NotADem() when notADem != null:
        return notADem(_that);
      case FfiError_InvalidInput() when invalidInput != null:
        return invalidInput(_that);
      case FfiError_Core() when core != null:
        return core(_that);
      case FfiError_TooManyResources() when tooManyResources != null:
        return tooManyResources(_that);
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
    required TResult Function(FfiError_UnknownHandle value) unknownHandle,
    required TResult Function(FfiError_NotAGraph value) notAGraph,
    required TResult Function(FfiError_NotADem value) notADem,
    required TResult Function(FfiError_InvalidInput value) invalidInput,
    required TResult Function(FfiError_Core value) core,
    required TResult Function(FfiError_TooManyResources value) tooManyResources,
  }) {
    final _that = this;
    switch (_that) {
      case FfiError_UnknownHandle():
        return unknownHandle(_that);
      case FfiError_NotAGraph():
        return notAGraph(_that);
      case FfiError_NotADem():
        return notADem(_that);
      case FfiError_InvalidInput():
        return invalidInput(_that);
      case FfiError_Core():
        return core(_that);
      case FfiError_TooManyResources():
        return tooManyResources(_that);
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
    TResult? Function(FfiError_UnknownHandle value)? unknownHandle,
    TResult? Function(FfiError_NotAGraph value)? notAGraph,
    TResult? Function(FfiError_NotADem value)? notADem,
    TResult? Function(FfiError_InvalidInput value)? invalidInput,
    TResult? Function(FfiError_Core value)? core,
    TResult? Function(FfiError_TooManyResources value)? tooManyResources,
  }) {
    final _that = this;
    switch (_that) {
      case FfiError_UnknownHandle() when unknownHandle != null:
        return unknownHandle(_that);
      case FfiError_NotAGraph() when notAGraph != null:
        return notAGraph(_that);
      case FfiError_NotADem() when notADem != null:
        return notADem(_that);
      case FfiError_InvalidInput() when invalidInput != null:
        return invalidInput(_that);
      case FfiError_Core() when core != null:
        return core(_that);
      case FfiError_TooManyResources() when tooManyResources != null:
        return tooManyResources(_that);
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
    TResult Function(int field0)? unknownHandle,
    TResult Function(int field0)? notAGraph,
    TResult Function(int field0)? notADem,
    TResult Function(String field0)? invalidInput,
    TResult Function(String field0)? core,
    TResult Function(int field0)? tooManyResources,
    required TResult orElse(),
  }) {
    final _that = this;
    switch (_that) {
      case FfiError_UnknownHandle() when unknownHandle != null:
        return unknownHandle(_that.field0);
      case FfiError_NotAGraph() when notAGraph != null:
        return notAGraph(_that.field0);
      case FfiError_NotADem() when notADem != null:
        return notADem(_that.field0);
      case FfiError_InvalidInput() when invalidInput != null:
        return invalidInput(_that.field0);
      case FfiError_Core() when core != null:
        return core(_that.field0);
      case FfiError_TooManyResources() when tooManyResources != null:
        return tooManyResources(_that.field0);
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
    required TResult Function(int field0) unknownHandle,
    required TResult Function(int field0) notAGraph,
    required TResult Function(int field0) notADem,
    required TResult Function(String field0) invalidInput,
    required TResult Function(String field0) core,
    required TResult Function(int field0) tooManyResources,
  }) {
    final _that = this;
    switch (_that) {
      case FfiError_UnknownHandle():
        return unknownHandle(_that.field0);
      case FfiError_NotAGraph():
        return notAGraph(_that.field0);
      case FfiError_NotADem():
        return notADem(_that.field0);
      case FfiError_InvalidInput():
        return invalidInput(_that.field0);
      case FfiError_Core():
        return core(_that.field0);
      case FfiError_TooManyResources():
        return tooManyResources(_that.field0);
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
    TResult? Function(int field0)? unknownHandle,
    TResult? Function(int field0)? notAGraph,
    TResult? Function(int field0)? notADem,
    TResult? Function(String field0)? invalidInput,
    TResult? Function(String field0)? core,
    TResult? Function(int field0)? tooManyResources,
  }) {
    final _that = this;
    switch (_that) {
      case FfiError_UnknownHandle() when unknownHandle != null:
        return unknownHandle(_that.field0);
      case FfiError_NotAGraph() when notAGraph != null:
        return notAGraph(_that.field0);
      case FfiError_NotADem() when notADem != null:
        return notADem(_that.field0);
      case FfiError_InvalidInput() when invalidInput != null:
        return invalidInput(_that.field0);
      case FfiError_Core() when core != null:
        return core(_that.field0);
      case FfiError_TooManyResources() when tooManyResources != null:
        return tooManyResources(_that.field0);
      case _:
        return null;
    }
  }
}

/// @nodoc

class FfiError_UnknownHandle extends FfiError {
  const FfiError_UnknownHandle(this.field0) : super._();

  @override
  final int field0;

  /// Create a copy of FfiError
  /// with the given fields replaced by the non-null parameter values.
  @JsonKey(includeFromJson: false, includeToJson: false)
  @pragma('vm:prefer-inline')
  $FfiError_UnknownHandleCopyWith<FfiError_UnknownHandle> get copyWith =>
      _$FfiError_UnknownHandleCopyWithImpl<FfiError_UnknownHandle>(
          this, _$identity);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other.runtimeType == runtimeType &&
            other is FfiError_UnknownHandle &&
            (identical(other.field0, field0) || other.field0 == field0));
  }

  @override
  int get hashCode {
    return Object.hash(runtimeType, field0);
  }

  @override
  String toString() {
    return 'FfiError.unknownHandle(field0: $field0)';
  }
}

/// @nodoc
abstract mixin class $FfiError_UnknownHandleCopyWith<$Res>
    implements $FfiErrorCopyWith<$Res> {
  factory $FfiError_UnknownHandleCopyWith(FfiError_UnknownHandle value,
          $Res Function(FfiError_UnknownHandle) _then) =
      _$FfiError_UnknownHandleCopyWithImpl;
  @useResult
  $Res call({int field0});
}

/// @nodoc
class _$FfiError_UnknownHandleCopyWithImpl<$Res>
    implements $FfiError_UnknownHandleCopyWith<$Res> {
  _$FfiError_UnknownHandleCopyWithImpl(this._self, this._then);

  final FfiError_UnknownHandle _self;
  final $Res Function(FfiError_UnknownHandle) _then;

  /// Create a copy of FfiError
  /// with the given fields replaced by the non-null parameter values.
  @pragma('vm:prefer-inline')
  $Res call({
    Object? field0 = null,
  }) {
    return _then(FfiError_UnknownHandle(
      null == field0
          ? _self.field0
          : field0 // ignore: cast_nullable_to_non_nullable
              as int,
    ));
  }
}

/// @nodoc

class FfiError_NotAGraph extends FfiError {
  const FfiError_NotAGraph(this.field0) : super._();

  @override
  final int field0;

  /// Create a copy of FfiError
  /// with the given fields replaced by the non-null parameter values.
  @JsonKey(includeFromJson: false, includeToJson: false)
  @pragma('vm:prefer-inline')
  $FfiError_NotAGraphCopyWith<FfiError_NotAGraph> get copyWith =>
      _$FfiError_NotAGraphCopyWithImpl<FfiError_NotAGraph>(this, _$identity);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other.runtimeType == runtimeType &&
            other is FfiError_NotAGraph &&
            (identical(other.field0, field0) || other.field0 == field0));
  }

  @override
  int get hashCode {
    return Object.hash(runtimeType, field0);
  }

  @override
  String toString() {
    return 'FfiError.notAGraph(field0: $field0)';
  }
}

/// @nodoc
abstract mixin class $FfiError_NotAGraphCopyWith<$Res>
    implements $FfiErrorCopyWith<$Res> {
  factory $FfiError_NotAGraphCopyWith(
          FfiError_NotAGraph value, $Res Function(FfiError_NotAGraph) _then) =
      _$FfiError_NotAGraphCopyWithImpl;
  @useResult
  $Res call({int field0});
}

/// @nodoc
class _$FfiError_NotAGraphCopyWithImpl<$Res>
    implements $FfiError_NotAGraphCopyWith<$Res> {
  _$FfiError_NotAGraphCopyWithImpl(this._self, this._then);

  final FfiError_NotAGraph _self;
  final $Res Function(FfiError_NotAGraph) _then;

  /// Create a copy of FfiError
  /// with the given fields replaced by the non-null parameter values.
  @pragma('vm:prefer-inline')
  $Res call({
    Object? field0 = null,
  }) {
    return _then(FfiError_NotAGraph(
      null == field0
          ? _self.field0
          : field0 // ignore: cast_nullable_to_non_nullable
              as int,
    ));
  }
}

/// @nodoc

class FfiError_NotADem extends FfiError {
  const FfiError_NotADem(this.field0) : super._();

  @override
  final int field0;

  /// Create a copy of FfiError
  /// with the given fields replaced by the non-null parameter values.
  @JsonKey(includeFromJson: false, includeToJson: false)
  @pragma('vm:prefer-inline')
  $FfiError_NotADemCopyWith<FfiError_NotADem> get copyWith =>
      _$FfiError_NotADemCopyWithImpl<FfiError_NotADem>(this, _$identity);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other.runtimeType == runtimeType &&
            other is FfiError_NotADem &&
            (identical(other.field0, field0) || other.field0 == field0));
  }

  @override
  int get hashCode {
    return Object.hash(runtimeType, field0);
  }

  @override
  String toString() {
    return 'FfiError.notADem(field0: $field0)';
  }
}

/// @nodoc
abstract mixin class $FfiError_NotADemCopyWith<$Res>
    implements $FfiErrorCopyWith<$Res> {
  factory $FfiError_NotADemCopyWith(
          FfiError_NotADem value, $Res Function(FfiError_NotADem) _then) =
      _$FfiError_NotADemCopyWithImpl;
  @useResult
  $Res call({int field0});
}

/// @nodoc
class _$FfiError_NotADemCopyWithImpl<$Res>
    implements $FfiError_NotADemCopyWith<$Res> {
  _$FfiError_NotADemCopyWithImpl(this._self, this._then);

  final FfiError_NotADem _self;
  final $Res Function(FfiError_NotADem) _then;

  /// Create a copy of FfiError
  /// with the given fields replaced by the non-null parameter values.
  @pragma('vm:prefer-inline')
  $Res call({
    Object? field0 = null,
  }) {
    return _then(FfiError_NotADem(
      null == field0
          ? _self.field0
          : field0 // ignore: cast_nullable_to_non_nullable
              as int,
    ));
  }
}

/// @nodoc

class FfiError_InvalidInput extends FfiError {
  const FfiError_InvalidInput(this.field0) : super._();

  @override
  final String field0;

  /// Create a copy of FfiError
  /// with the given fields replaced by the non-null parameter values.
  @JsonKey(includeFromJson: false, includeToJson: false)
  @pragma('vm:prefer-inline')
  $FfiError_InvalidInputCopyWith<FfiError_InvalidInput> get copyWith =>
      _$FfiError_InvalidInputCopyWithImpl<FfiError_InvalidInput>(
          this, _$identity);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other.runtimeType == runtimeType &&
            other is FfiError_InvalidInput &&
            (identical(other.field0, field0) || other.field0 == field0));
  }

  @override
  int get hashCode {
    return Object.hash(runtimeType, field0);
  }

  @override
  String toString() {
    return 'FfiError.invalidInput(field0: $field0)';
  }
}

/// @nodoc
abstract mixin class $FfiError_InvalidInputCopyWith<$Res>
    implements $FfiErrorCopyWith<$Res> {
  factory $FfiError_InvalidInputCopyWith(FfiError_InvalidInput value,
          $Res Function(FfiError_InvalidInput) _then) =
      _$FfiError_InvalidInputCopyWithImpl;
  @useResult
  $Res call({String field0});
}

/// @nodoc
class _$FfiError_InvalidInputCopyWithImpl<$Res>
    implements $FfiError_InvalidInputCopyWith<$Res> {
  _$FfiError_InvalidInputCopyWithImpl(this._self, this._then);

  final FfiError_InvalidInput _self;
  final $Res Function(FfiError_InvalidInput) _then;

  /// Create a copy of FfiError
  /// with the given fields replaced by the non-null parameter values.
  @pragma('vm:prefer-inline')
  $Res call({
    Object? field0 = null,
  }) {
    return _then(FfiError_InvalidInput(
      null == field0
          ? _self.field0
          : field0 // ignore: cast_nullable_to_non_nullable
              as String,
    ));
  }
}

/// @nodoc

class FfiError_Core extends FfiError {
  const FfiError_Core(this.field0) : super._();

  @override
  final String field0;

  /// Create a copy of FfiError
  /// with the given fields replaced by the non-null parameter values.
  @JsonKey(includeFromJson: false, includeToJson: false)
  @pragma('vm:prefer-inline')
  $FfiError_CoreCopyWith<FfiError_Core> get copyWith =>
      _$FfiError_CoreCopyWithImpl<FfiError_Core>(this, _$identity);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other.runtimeType == runtimeType &&
            other is FfiError_Core &&
            (identical(other.field0, field0) || other.field0 == field0));
  }

  @override
  int get hashCode {
    return Object.hash(runtimeType, field0);
  }

  @override
  String toString() {
    return 'FfiError.core(field0: $field0)';
  }
}

/// @nodoc
abstract mixin class $FfiError_CoreCopyWith<$Res>
    implements $FfiErrorCopyWith<$Res> {
  factory $FfiError_CoreCopyWith(
          FfiError_Core value, $Res Function(FfiError_Core) _then) =
      _$FfiError_CoreCopyWithImpl;
  @useResult
  $Res call({String field0});
}

/// @nodoc
class _$FfiError_CoreCopyWithImpl<$Res>
    implements $FfiError_CoreCopyWith<$Res> {
  _$FfiError_CoreCopyWithImpl(this._self, this._then);

  final FfiError_Core _self;
  final $Res Function(FfiError_Core) _then;

  /// Create a copy of FfiError
  /// with the given fields replaced by the non-null parameter values.
  @pragma('vm:prefer-inline')
  $Res call({
    Object? field0 = null,
  }) {
    return _then(FfiError_Core(
      null == field0
          ? _self.field0
          : field0 // ignore: cast_nullable_to_non_nullable
              as String,
    ));
  }
}

/// @nodoc

class FfiError_TooManyResources extends FfiError {
  const FfiError_TooManyResources(this.field0) : super._();

  @override
  final int field0;

  /// Create a copy of FfiError
  /// with the given fields replaced by the non-null parameter values.
  @JsonKey(includeFromJson: false, includeToJson: false)
  @pragma('vm:prefer-inline')
  $FfiError_TooManyResourcesCopyWith<FfiError_TooManyResources> get copyWith =>
      _$FfiError_TooManyResourcesCopyWithImpl<FfiError_TooManyResources>(
          this, _$identity);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other.runtimeType == runtimeType &&
            other is FfiError_TooManyResources &&
            (identical(other.field0, field0) || other.field0 == field0));
  }

  @override
  int get hashCode {
    return Object.hash(runtimeType, field0);
  }

  @override
  String toString() {
    return 'FfiError.tooManyResources(field0: $field0)';
  }
}

/// @nodoc
abstract mixin class $FfiError_TooManyResourcesCopyWith<$Res>
    implements $FfiErrorCopyWith<$Res> {
  factory $FfiError_TooManyResourcesCopyWith(FfiError_TooManyResources value,
          $Res Function(FfiError_TooManyResources) _then) =
      _$FfiError_TooManyResourcesCopyWithImpl;
  @useResult
  $Res call({int field0});
}

/// @nodoc
class _$FfiError_TooManyResourcesCopyWithImpl<$Res>
    implements $FfiError_TooManyResourcesCopyWith<$Res> {
  _$FfiError_TooManyResourcesCopyWithImpl(this._self, this._then);

  final FfiError_TooManyResources _self;
  final $Res Function(FfiError_TooManyResources) _then;

  /// Create a copy of FfiError
  /// with the given fields replaced by the non-null parameter values.
  @pragma('vm:prefer-inline')
  $Res call({
    Object? field0 = null,
  }) {
    return _then(FfiError_TooManyResources(
      null == field0
          ? _self.field0
          : field0 // ignore: cast_nullable_to_non_nullable
              as int,
    ));
  }
}

// dart format on
