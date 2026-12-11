# MessageRepliesPlugin reaches the app's notification listener by reflection:
# notification_listener_service's NotificationListener.getInstance(). The
# class keeps its name through the manifest; the method must keep its own.
-keepclassmembers class notification.listener.service.NotificationListener {
    public static *** getInstance();
}
