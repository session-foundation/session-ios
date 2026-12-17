// Copyright © 2024 Rangeproof Pty Ltd. All rights reserved.
//
// stringlint:disable

import Foundation
import Combine

public class Dependencies: FeatureStorageType {
    static let userInfoKey: CodingUserInfoKey = CodingUserInfoKey(rawValue: "session.dependencies.codingOptions")!
    
    /// The `isRTLRetriever` is handled differently from normal dependencies because it's not really treated as such (it's more of
    /// a convenience thing than anything) as such it's held outside of the `DependencyStorage`
    @ThreadSafeObject private static var cachedIsRTLRetriever: (requiresMainThread: Bool, retriever: () -> Bool) = (false, { false })
    @ThreadSafeObject private var storage: DependencyStorage = DependencyStorage()
    
    fileprivate typealias DependencyChange = (Dependencies.Key, DependencyStorage.Value?)
    fileprivate let dependencyChangeStream: CancellationAwareAsyncStream<DependencyChange> = CancellationAwareAsyncStream()

    // MARK: - Subscript Access
    
    public subscript<S>(singleton singleton: SingletonConfig<S>) -> S { getOrCreate(singleton) }
    public subscript<M, I>(cache cache: CacheConfig<M, I>) -> I { getOrCreate(cache).immutable(cache: cache, using: self) }
    public subscript(defaults defaults: UserDefaultsConfig) -> UserDefaultsType { getOrCreate(defaults) }
    public subscript<T: FeatureOption>(feature feature: FeatureConfig<T>) -> T { getOrCreate(feature).currentValue(in: self) }
    
    // MARK: - Global Values, Timing and Async Handling
    
    public static var isRTL: Bool {
        /// Determining `isRTL` might require running on the main thread (it may need to accesses UIKit), if it requires the main thread but
        /// we are on a different thread then just default to `false` to prevent the background thread from potentially lagging and/or crashing
        guard !cachedIsRTLRetriever.requiresMainThread || Thread.isMainThread else { return false }
        
        return cachedIsRTLRetriever.retriever()
    }
    
    public var dateNow: Date {
        let customTimestamp: TimeInterval = self[feature: .customDateTime]
        
        return (customTimestamp > 0 ?
            Date(timeIntervalSince1970: customTimestamp) :
            Date()
        )
    }
    
    /// The date the app was first installed, taken from the creation date of the documents directory unless the
    /// `customFirstInstallDateTime` feature overrides it. If the creation date cannot be read this returns `Date.distantPast`,
    /// so anything waiting for the app to have been installed for a while is not held back indefinitely
    public var appInstallationDate: Date {
        if hasSet(feature: .customFirstInstallDateTime) {
            return Date(timeIntervalSince1970: self[feature: .customFirstInstallDateTime])
        }
        
        let attributes: [FileAttributeKey: Any]? = try? self[singleton: .fileManager]
            .attributesOfItem(atPath: self[singleton: .fileManager].documentsDirectoryPath)
        
        return (attributes?[.creationDate] as? Date ?? Date.distantPast)
    }
    public var fixedTime: Int { 0 }
    public var forceSynchronous: Bool { false }
    
    public func timestampNowMsWithOffset<T: Numeric>(offsetMs: Int64) -> T {
        let timestampNowMs: Int64 = (Int64(floor(dateNow.timeIntervalSince1970 * 1000)) + offsetMs)
        
        guard let convertedTimestampNowMs: T = T(exactly: timestampNowMs) else {
            Log.critical("Failed to convert the timestamp to the desired type: \(type(of: T.self)).")
            return 0
        }
        
        return convertedTimestampNowMs
    }
    
    public func sleep(for interval: DispatchTimeInterval) async throws {
        try await Task.sleep(for: interval)
    }
    
    // MARK: - Initialization
    
    public static func createEmpty() -> Dependencies { return Dependencies() }
    
    // MARK: - Functions
    
    @discardableResult public func mutate<M, I, R>(
        cache: CacheConfig<M, I>,
        _ mutation: (M) -> R
    ) -> R {
        return getOrCreate(cache).performMap { erasedValue in
            guard let value: M = (erasedValue as? M) else {
                /// This code path should never happen (and is essentially invalid if it does) but in order to avoid neeing to return
                /// a nullable type or force-casting this is how we need to do things)
                Log.critical("Failed to convert erased cache value for '\(cache.identifier)' to expected type: \(M.self)")
                let key: Dependencies.Key = Dependencies.Key.Variant.cache.key(cache.identifier)
                let fallbackValue: M = cache.createInstance(self, key)
                return mutation(fallbackValue)
            }
            
            return mutation(value)
        }
    }
    
    @discardableResult public func mutate<M, I, R>(
        cache: CacheConfig<M, I>,
        _ mutation: (M) throws -> R
    ) throws -> R {
        return try getOrCreate(cache).performMap { erasedValue in
            guard let value: M = (erasedValue as? M) else {
                /// This code path should never happen (and is essentially invalid if it does) but in order to avoid neeing to return
                /// a nullable type or force-casting this is how we need to do things)
                Log.critical("Failed to convert erased cache value for '\(cache.identifier)' to expected type: \(M.self)")
                let key: Dependencies.Key = Dependencies.Key.Variant.cache.key(cache.identifier)
                let fallbackValue: M = cache.createInstance(self, key)
                return try mutation(fallbackValue)
            }
            
            return try mutation(value)
        }
    }
    
    @discardableResult public func mutateAsyncAware<M, I, R>(
        cache: CacheConfig<M, I>,
        _ mutation: (M) -> R
    ) async -> R {
        return mutate(cache: cache, mutation)
    }
    
    @discardableResult public func mutateAsyncAware<M, I, R>(
        cache: CacheConfig<M, I>,
        _ mutation: (M) throws -> R
    ) async throws -> R {
        return try mutate(cache: cache, mutation)
    }
    
    // MARK: - Random
    
    public func randomUUID() -> UUID {
        return UUID()
    }
    
    public func randomElement<T: Collection>(_ collection: T) -> T.Element? {
        return collection.randomElement()
    }
    
    public func randomElement<T>(_ elements: Set<T>) -> T? {
        return elements.randomElement()
    }
    
    public func popRandomElement<T>(_ elements: inout Set<T>) -> T? {
        return elements.popRandomElement()
    }
    
    // MARK: - Instance management
    
    public func has<S>(singleton: SingletonConfig<S>) -> Bool {
        let key: Dependencies.Key = Key.Variant.singleton.key(singleton.identifier)
        let value: S? = _storage.performMap({
            guard $0.instances[key]?.isNoop == false else { return nil }
            
            return $0.instances[key]?.value(as: S.self)
        })
        
        return (value != nil)
    }
    
    public func has<M, I>(cache: CacheConfig<M, I>) -> Bool {
        let key: Dependencies.Key = Key.Variant.cache.key(cache.identifier)
        let value: ThreadSafeObject<MutableCacheType>? = _storage.performMap({
            guard $0.instances[key]?.isNoop == false else { return nil }
            // TODO: Test this!!!
            return $0.instances[key]?.value(as: ThreadSafeObject<MutableCacheType>.self)
        })
        
        return (value != nil)
    }
    
    public func warm<S>(singleton: SingletonConfig<S>) {
        _ = getOrCreate(singleton)
    }
    
    public func warm<M, I>(cache: CacheConfig<M, I>) {
        _ = getOrCreate(cache)
    }
    
    public func set<S>(singleton: SingletonConfig<S>, to instance: S) {
        let isNoop: Bool = (instance is NoopDependency)
        setValue(instance, typedStorage: .singleton(instance, isNoop: isNoop), key: singleton.identifier)
    }
    
    public func set<M, I>(cache: CacheConfig<M, I>, to instance: M) {
        let value: ThreadSafeObject<MutableCacheType> = ThreadSafeObject(cache.mutableInstance(instance))
        let isNoop: Bool = (instance is NoopDependency)
        setValue(value, typedStorage: .cache(value, isNoop: isNoop), key: cache.identifier)
    }
    
    public func remove<S>(singleton: SingletonConfig<S>) {
        removeValue(singleton.identifier, of: .singleton)
    }
    
    public func remove<M, I>(cache: CacheConfig<M, I>) {
        removeValue(cache.identifier, of: .cache)
    }
    
    public func removeAll() {
        _storage.performUpdate { storage in
            storage.instances.removeAll()
            return storage
        }
    }
    
    public static func setIsRTLRetriever(requiresMainThread: Bool, isRTLRetriever: @escaping () -> Bool) {
        _cachedIsRTLRetriever.set(to: (requiresMainThread, isRTLRetriever))
    }
    
    internal func untilInitialised(targetKey: Dependencies.Key) async {
        /// If we already have an instance (which isn't a `NoopDependency`) then no need to observe the stream
        guard !_storage.performMap({ $0.instances[targetKey]?.isNoop == false }) else { return }
        
        if #available(iOS 16.0, *) {
            for await (key, instance) in dependencyChangeStream.stream {
                /// If the target instance has been set (and isn't a `NoopDependency`) then we can stop waiting (observing the stream)
                if key == targetKey && instance?.isNoop == false {
                    break
                }
            }
        }
        else {
            /// iOS 15 doesn't support dependency observation so work around it with a loop
            while true {
                do { try await Task.sleep(for: .milliseconds(250)) }
                catch {
                    Log.error("Failed to wait until \(targetKey) initialised: \(error)")
                    break
                }
                
                /// If the instance is no longer a `NoopDependency` then we can stop waiting
                if _storage.performMap({ $0.instances[targetKey]?.isNoop == false }) {
                    break
                }
            }
        }
    }
    
    public func untilInitialised<S>(singleton: SingletonConfig<S>) async {
        await untilInitialised(targetKey: Key.Variant.singleton.key(singleton.identifier))
    }
    
    public func untilInitialised<M, I>(cache: CacheConfig<M, I>) async {
        await untilInitialised(targetKey: Key.Variant.cache.key(cache.identifier))
    }
    
    // MARK: - FeatureStorageType

    public var hardfork: Int { self[defaults: .standard, key: .hardfork] }
    public var softfork: Int { self[defaults: .standard, key: .hardfork] }
    
    public func rawFeatureValue(forKey defaultName: String) -> Any? {
        return self[defaults: .appGroup].object(forKey: defaultName)
    }
    
    public func storeFeatureValue(_ value: Any, forKey defaultName: String) {
        return self[defaults: .appGroup].set(value, forKey: defaultName)
    }
    
    public func removeFeatureValue(forKey defaultName: String) {
        self[defaults: .appGroup].removeObject(forKey: defaultName, using: self)
    }
}

// MARK: - Cache Management

private extension ThreadSafeObject<MutableCacheType> {
    func immutable<M, I>(cache: CacheConfig<M, I>, using dependencies: Dependencies) -> I {
        let key: Dependencies.Key = Dependencies.Key.Variant.cache.key(cache.identifier)
        
        return cache.immutableInstance(
            (self.wrappedValue as? M) ??
            cache.createInstance(dependencies, key)
        )
    }
}

// MARK: - Feature Management

public extension Dependencies {
    func hasSet<T: FeatureOption>(feature: FeatureConfig<T>) -> Bool {
        let key: Dependencies.Key = Key.Variant.feature.key(feature.identifier)
        let typedValue: DependencyStorage.Value? = _storage.performMap { $0.instances[key] }
        let instance: Feature<T> = (
            typedValue?.value(as: Feature<T>.self) ??
            feature.createInstance(self, key)
        )
        
        return instance.hasStoredValue(in: self)
    }
    
    func set<T: FeatureOption>(feature: FeatureConfig<T>, to updatedFeature: T) {
        let key: Dependencies.Key = Key.Variant.feature.key(feature.identifier)
        let typedValue: DependencyStorage.Value? = _storage.performMap { $0.instances[key] }
        
        /// Update the cached & in-memory values
        let instance: Feature<T> = (
            typedValue?.value(as: Feature<T>.self) ??
            feature.createInstance(self, key)
        )
        let isNoop: Bool = (instance is NoopDependency)
        instance.setValue(to: updatedFeature, in: self)
        setValue(instance, typedStorage: .feature(instance, isNoop: isNoop), key: feature.identifier)
        
        /// Notify observers
        notifyAsync(events: [
            ObservedEvent(key: .feature(feature), value: updatedFeature),
            ObservedEvent(key: .featureGroup(feature), value: nil)
        ])
    }
    
    func reset<T: FeatureOption>(feature: FeatureConfig<T>) {
        let key: Dependencies.Key = Key.Variant.feature.key(feature.identifier)
        
        /// Reset the cached and in-memory values
        _storage.perform { storage in
            storage.instances[key]?
                .value(as: Feature<T>.self)?
                .removeValue(from: self)
        }
        removeValue(feature.identifier, of: .feature)
        
        /// Notify observers
        notifyAsync(events: [
            ObservedEvent(key: .feature(feature), value: nil),
            ObservedEvent(key: .featureGroup(feature), value: nil)
        ])
    }
    
    func defaultValue<T: FeatureOption>(feature: FeatureConfig<T>) -> T? {
        let key: Dependencies.Key = Dependencies.Key.Variant.feature.key(feature.identifier)
        
        return feature.createInstance(self, key).defaultOption
    }
}

// MARK: - DependenciesError

public enum DependenciesError: Error {
    case missingDependencies
}

// MARK: - Storage Management

public extension Dependencies {
    struct Key: Hashable, CustomStringConvertible {
        public enum Variant: String {
            case singleton
            case cache
            case userDefaults
            case feature
            
            public func key(_ identifier: String) -> Key {
                return Key(identifier, of: self)
            }
        }
        
        public let identifier: String
        public let variant: Variant
        public var description: String { "\(variant): \(identifier)" }
        
        fileprivate init(_ identifier: String, of variant: Variant) {
            self.identifier = identifier
            self.variant = variant
        }
    }
}

private extension Dependencies {
    class DependencyStorage {
        var initializationLocks: [Key: NSLock] = [:]
        var instances: [Key: Value] = [:]
        
        enum Value {
            case singleton(Any, isNoop: Bool)
            case cache(ThreadSafeObject<MutableCacheType>, isNoop: Bool)
            case userDefaults(UserDefaultsType, isNoop: Bool)
            case feature(any FeatureType, isNoop: Bool)
            
            var isNoop: Bool {
                switch self {
                    case .singleton(_, let isNoop), .userDefaults(_, let isNoop),
                        .feature(_, let isNoop), .cache(_, let isNoop):
                        return isNoop
                }
            }
            
            func distinctKey(for identifier: String) -> Key {
                switch self {
                    case .singleton: return Key(identifier, of: .singleton)
                    case .cache: return Key(identifier, of: .cache)
                    case .userDefaults: return Key(identifier, of: .userDefaults)
                    case .feature: return Key(identifier, of: .feature)
                }
            }
            
            func value<T>(as type: T.Type) -> T? {
                switch self {
                    case .singleton(let value, _): return value as? T
                    case .cache(let value, _): return value as? T
                    case .userDefaults(let value, _): return value as? T
                    case .feature(let value, _): return value as? T
                }
            }
        }
    }
    
    private func getOrCreate<S>(_ singleton: SingletonConfig<S>) -> S {
        let key: Dependencies.Key = Dependencies.Key.Variant.singleton.key(singleton.identifier)
        
        return getOrCreateInstance(
            identifier: singleton.identifier,
            constructor: .singleton { singleton.createInstance(self, key) }
        )
    }
    
    private func getOrCreate<M, I>(_ cache: CacheConfig<M, I>) -> ThreadSafeObject<MutableCacheType> {
        let key: Dependencies.Key = Dependencies.Key.Variant.cache.key(cache.identifier)
        
        return getOrCreateInstance(
            identifier: cache.identifier,
            constructor: .cache { ThreadSafeObject(cache.mutableInstance(cache.createInstance(self, key))) }
        )
    }
    
    private func getOrCreate(_ defaults: UserDefaultsConfig) -> UserDefaultsType {
        let key: Dependencies.Key = Dependencies.Key.Variant.userDefaults.key(defaults.identifier)
        
        return getOrCreateInstance(
            identifier: defaults.identifier,
            constructor: .userDefaults { defaults.createInstance(self, key) }
        )
    }
    
    private func getOrCreate<T: FeatureOption>(_ feature: FeatureConfig<T>) -> Feature<T> {
        let key: Dependencies.Key = Dependencies.Key.Variant.feature.key(feature.identifier)
        
        return getOrCreateInstance(
            identifier: feature.identifier,
            constructor: .feature { feature.createInstance(self, key) }
        )
    }
    
    // MARK: - Instance upserting
    
    /// Retrieves the current instance or, if one doesn't exist, uses the `StorageHelper.Info<Value>` to create a new instance
    /// and store it
    private func getOrCreateInstance<Value>(
        identifier: String,
        constructor: DependencyStorage.Constructor<Value>
    ) -> Value {
        let key: Dependencies.Key = constructor.variant.key(identifier)
        
        /// If we already have an instance then just return that (need to get a `writeLock` here because accessing values on a class
        /// isn't thread safe so we need to block during access)
        if let existingValue: Value = _storage.performMap({ $0.instances[key]?.value(as: Value.self) }) {
            return existingValue
        }
        
        /// Otherwise we need to prevent multiple threads initialising **this** dependency, this is done with it's own
        /// separate lock
        let initializationLock: NSLock = _storage.performUpdateAndMap { storage in
            if let existingLock = storage.initializationLocks[key] {
                return (storage, existingLock)
            }
            
            let newLock = NSLock()
            storage.initializationLocks[key] = newLock
            return (storage, newLock)
        }
        
        /// Acquire the `initializationLock`
        initializationLock.lock()
        defer { initializationLock.unlock() }
        
        /// Now that we have acquired the `initializationLock` we need to check if an instance was created on another
        /// thread while we were waiting
        if let existingValue: Value = _storage.performMap({ $0.instances[key]?.value(as: Value.self) }) {
            return existingValue
        }
        
        /// Create an instance of the dependency **outside** of the `storage` lock (to prevent the initialiser of another
        /// dependency from causing a deadlock)
        let instance: (typedStorage: DependencyStorage.Value, value: Value) = constructor.create()
        
        /// Finally we can store the newly created dependency (this will acquire a `storage` lock again
        return setValue(instance.value, typedStorage: instance.typedStorage, key: identifier)
    }
    
    /// Convenience method to store a dependency instance in memory in a thread-safe way
    @discardableResult private func setValue<T>(_ value: T, typedStorage: DependencyStorage.Value, key: String) -> T {
        let finalKey: Key = typedStorage.distinctKey(for: key)
        let result: T = _storage.performUpdateAndMap { storage in
            storage.instances[finalKey] = typedStorage
            return (storage, value)
        }
        
        /// We generally _shouldn't_ be setting a dependency to a no-op value so log a warning when we do so
        if typedStorage.isNoop {
            Log.warn("Setting noop dependency for \(key)")
        }
        
        Task { await dependencyChangeStream.send((finalKey, typedStorage)) }
        return result
    }
    
    /// Convenience method to remove a dependency instance from memory in a thread-safe way
    private func removeValue(_ key: String, of variant: Key.Variant) {
        let finalKey: Key = variant.key(key)
        _storage.performUpdate { storage in
            storage.instances.removeValue(forKey: finalKey)
            return storage
        }
        
        Task { await dependencyChangeStream.send((finalKey, nil)) }
    }
}
 
// MARK: - DSL

private extension Dependencies.DependencyStorage {
    struct Constructor<T> {
        let variant: Dependencies.Key.Variant
        let create: () -> (typedStorage: Dependencies.DependencyStorage.Value, value: T)
        
        static func singleton(_ constructor: @escaping () -> T) -> Constructor<T> {
            return Constructor(variant: .singleton) {
                let instance: T = constructor()
                let isNoop: Bool = (instance is NoopDependency)
                
                return (.singleton(instance, isNoop: isNoop), instance)
            }
        }
        
        static func cache(_ constructor: @escaping () -> T) -> Constructor<T> where T: ThreadSafeObject<MutableCacheType> {
            return Constructor(variant: .cache) {
                /// We need to peek at the wrapped value to check if it's a `NoopDependency` so use `performMap` to access
                /// it safely
                let instance: T = constructor()
                let isNoop: Bool = instance.performMap { $0 is NoopDependency }
                
                return (.cache(instance, isNoop: isNoop), instance)
            }
        }
        
        static func userDefaults(_ constructor: @escaping () -> T) -> Constructor<T> where T == UserDefaultsType {
            return Constructor(variant: .userDefaults) {
                let instance: T = constructor()
                let isNoop: Bool = (instance is NoopDependency)
                
                return (.userDefaults(instance, isNoop: isNoop), instance)
            }
        }
        
        static func feature(_ constructor: @escaping () -> T) -> Constructor<T> where T: FeatureType {
            return Constructor(variant: .feature) {
                let instance: T = constructor()
                let isNoop: Bool = (instance is NoopDependency)
                
                return (.feature(instance, isNoop: isNoop), instance)
            }
        }
    }
}

// MARK: - Async/Await

public extension Dependencies {
    /// This function builds without issue on iOS 15 but unfortunately it ends up crashing due to the incomplete async/await implementation
    /// that was included in that version. Everything works without issues (or crashes) on iOS 16 and above though hence the `@available`
    /// restrictions in place
    @available(iOS 16.0, *)
    private func stream<T>(key: Dependencies.Key, initialValueRetriever: (@escaping () -> T?)) -> AsyncStream<T> {
        return dependencyChangeStream.stream
            .filter { changedKey, _ in changedKey == key }
            .compactMap { _, changedValue in changedValue?.value(as: T.self) }
            .prepend(initialValueRetriever())
            .asAsyncStream()
    }
    
    @available(iOS 16.0, *)
    func stream<T>(key: Dependencies.Key, of type: T.Type) -> AsyncStream<T> {
        return stream(key: key, initialValueRetriever: { nil })
    }
    
    @available(iOS 16.0, *)
    func stream<S>(singleton: SingletonConfig<S>) -> AsyncStream<S> {
        let key = Dependencies.Key.Variant.singleton.key(singleton.identifier)
        
        return stream(key: key, initialValueRetriever: { [weak self] in self?[singleton: singleton] })
    }
    
    @available(iOS 16.0, *)
    func stream<M, I>(cache: CacheConfig<M, I>) -> AsyncStream<I> {
        let key = Dependencies.Key.Variant.cache.key(cache.identifier)
        
        return stream(key: key, initialValueRetriever: { [weak self] in self?[cache: cache] })
    }
    
    @available(iOS 16.0, *)
    func stream<T: FeatureOption>(feature: FeatureConfig<T>) -> AsyncStream<T> {
        let key = Dependencies.Key.Variant.feature.key(feature.identifier)
        
        return stream(key: key, initialValueRetriever: { [weak self] in self?[feature: feature] })
    }
}
