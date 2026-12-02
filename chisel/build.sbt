// Chisel generator for the Viterbi decoder in ../src (the Verilog there stays
// the source of truth for the TT and FPGA builds).
//
// Chisel 6.7 / Scala 2.13.16 match Chipyard 1.15.0.
//
// VITERBI_BUILD_DIR (optional) moves target/ and the ChiselSim scratch
// space out of the source tree, e.g. onto a bigger drive.
ThisBuild / scalaVersion := "2.13.16"
ThisBuild / organization := "io.github.ashvin"
ThisBuild / version      := "0.1.0"

val chiselVersion = "6.7.0"

val buildDir = sys.env.get("VITERBI_BUILD_DIR").map(file)

lazy val viterbi = (project in file("."))
  .settings(
    target := buildDir.map(_ / "target").getOrElse(target.value),
    name := "viterbi-chisel",
    libraryDependencies ++= Seq(
      "org.chipsalliance" %% "chisel"    % chiselVersion,
      "org.scalatest"     %% "scalatest" % "3.2.19" % Test
    ),
    addCompilerPlugin("org.chipsalliance" % "chisel-plugin" % chiselVersion cross CrossVersion.full),
    scalacOptions ++= Seq(
      "-language:reflectiveCalls",
      "-deprecation",
      "-feature",
      "-Xcheckinit",
      "-Ymacro-annotations"
    ),
    Test / fork := true,
    Test / javaOptions ++= Seq("-Xmx1g") ++
      buildDir.map(d => s"-Djava.io.tmpdir=${d / "tmp"}").toSeq,
    Test / parallelExecution := false
  )
