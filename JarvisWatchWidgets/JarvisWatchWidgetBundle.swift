import SwiftUI
import WidgetKit

/// What the Watch app hands WidgetKit: its Smart Stack widget, and on watchOS 26 the Action
/// button's control. Controls arrived with watchOS 26, so the control is listed only there.
@main
struct JarvisWatchWidgetBundle: WidgetBundle {
    var body: some Widget {
        JarvisStatusWidget()
        if #available(watchOS 26.0, *) {
            DictateNoteControl()
        }
    }
}
