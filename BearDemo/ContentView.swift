//
//  ContentView.swift
//  BearDemo
//
//  Created by issuser on 2026/12/22.
//

import SwiftUI
import SwiftData

struct ContentView: View {
    var body: some View {
        TabView {
            FFmpegExamplesView()
                .tabItem {
                    Label("FFmpeg 示例", systemImage: "film.stack")
                }
            SystemCompareView()
                .tabItem {
                    Label("系统库对比", systemImage: "swift")
                }
            ToolboxExamplesView()
                .tabItem {
                    Label("底层框架", systemImage: "cpu")
                }
        }
    }
}
