// Standalone compile check of the Chipyard peripheral (viterbi.chipyard)
// against rocket-chip built from source, without the rest of Chipyard.
// Inside Chipyard this file is not used; see ../README.md.
//
// ROCKETCHIP_SRC must point at a directory holding the sources Chipyard
// 1.15.0 pins (see ../README.md for the commits):
//   rocket-chip/  cde/  diplomacy/  hardfloat/
// VITERBI_BUILD_DIR (optional) moves all target/ directories out of the tree.
val chiselVersion = "6.7.0"
ThisBuild / scalaVersion := "2.13.16"

val rc       = file(sys.env.getOrElse("ROCKETCHIP_SRC", sys.error("set ROCKETCHIP_SRC (see chipyard/build.sbt)")))
val buildDir = sys.env.get("VITERBI_BUILD_DIR").map(d => file(d) / "chipyard")

def common(name: String) = Seq(
  target := buildDir.map(_ / name).getOrElse(target.value),
  scalacOptions ++= Seq("-deprecation", "-unchecked", "-Ymacro-annotations", "-language:reflectiveCalls"),
  libraryDependencies ++= Seq(
    "com.lihaoyi"    %% "sourcecode"    % "0.3.1",
    "org.scala-lang"  % "scala-reflect" % scalaVersion.value)
)
val chisel = Seq(
  libraryDependencies += "org.chipsalliance" %% "chisel" % chiselVersion,
  addCompilerPlugin("org.chipsalliance" % "chisel-plugin" % chiselVersion cross CrossVersion.full)
)

lazy val cde = (project in file("build-cde"))
  .settings(common("cde"))
  .settings(Compile / scalaSource := rc / "cde/cde/src/chipsalliance/rocketchip")

lazy val diplomacy = (project in file("build-diplomacy"))
  .dependsOn(cde)
  .settings(common("diplomacy"), chisel)
  .settings(Compile / scalaSource := rc / "diplomacy/diplomacy/src/diplomacy")

lazy val hardfloat = (project in file("build-hardfloat"))
  .settings(common("hardfloat"), chisel)
  .settings(Compile / scalaSource := rc / "hardfloat/hardfloat/src/main/scala")

lazy val rocketMacros = (project in file("build-macros"))
  .settings(common("macros"))
  .settings(Compile / scalaSource := rc / "rocket-chip/macros/src/main/scala")

lazy val rocketchip = (project in file("build-rocketchip"))
  .dependsOn(hardfloat, rocketMacros, diplomacy, cde)
  .settings(common("rocketchip"), chisel)
  .settings(
    Compile / scalaSource := rc / "rocket-chip/src/main/scala",
    Compile / resourceDirectory := rc / "rocket-chip/src/main/resources",
    libraryDependencies ++= Seq(
      "com.lihaoyi"    %% "mainargs"       % "0.5.0",
      "org.json4s"     %% "json4s-jackson" % "4.0.5",
      "org.scala-graph" %% "graph-core"    % "1.13.5"))

// The generator core (../src) plus the peripheral (./src).
lazy val viterbiChipyard = (project in file("."))
  .dependsOn(rocketchip)
  .settings(common("viterbi"), chisel)
  .settings(
    Compile / unmanagedSourceDirectories += baseDirectory.value / ".." / "src" / "main" / "scala")
