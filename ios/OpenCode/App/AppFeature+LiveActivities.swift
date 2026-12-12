import ComposableArchitecture
import Foundation

extension AppFeature {
  /// Home's Live Activities and call log that can't outlive it: leaving Home (or another
  /// server's replacing it) ends them here, since Home never sees itself go.
  func endingLiveActivitiesWithHome<Base: Reducer<State, Action>>(_ base: Base) -> some Reducer<State, Action> {
    base
      // Leaving Home cancels a call without Home seeing it end.
      .onChange(of: { $0.home?.voiceCallActivity != nil }) { old, state in
        guard old, state.home == nil else { return .none }
        let voiceLiveActivity = voiceLiveActivity
        return .run { _ in await voiceLiveActivity.update(nil, nil) }
      }
      // So does a recording's.
      .onChange(of: { $0.home?.dictationActivity != nil }) { old, state in
        guard old, state.home == nil else { return .none }
        let dictationLiveActivity = dictationLiveActivity
        return .run { _ in await dictationLiveActivity.update(nil, nil) }
      }
      // And a followed run's, which can't update once its Home is gone.
      .onChange(of: { $0.home?.sessionActivity == nil ? nil : $0.home?.id }) { old, state in
        guard let old, state.home?.id != old else { return .none }
        let sessionLiveActivity = sessionLiveActivity
        return .run { _ in await sessionLiveActivity.update(nil, nil) }
      }
      // A call that goes with its Home never reaches a terminal phase, so
      // its log is saved here (saving one already saved does nothing).
      .onChange(of: { $0.home?.sessionDetail?.voice?.callLogID }) { old, state in
        guard let old, state.home?.sessionDetail?.voice?.callLogID != old else { return .none }
        let voiceCallLog = voiceCallLog
        return .run { _ in voiceCallLog.finish(old) }
      }
  }
}
