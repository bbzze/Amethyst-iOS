package com.mojang.text2speech;

public enum OperatingSystem {
    LINUX,
    WINDOWS,
    OSX,
    UNKNOWN;

    public static OperatingSystem get() {
        return OSX;
    }
}
