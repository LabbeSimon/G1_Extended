# ML Kit's Prompt API ships a bridge to Jetpack AppFunctions (tools an agent
# may call) without depending on androidx.appfunctions. This app never uses
# it, so those classes are absent on purpose and R8 must not stop on them.
-dontwarn androidx.appfunctions.**
