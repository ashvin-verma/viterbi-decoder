// Chisel generator for the Viterbi decoder in ../src (the Verilog there stays
// the source of truth for the TT and FPGA builds).
//
// Chisel 6.5 / Scala 2.13.14 match Chipyard 1.13.
ThisBuild / scalaVersion := "2.13.14"
ThisBuild / organization := "io.github.ashvin"
ThisBuild / version      := "0.1.0"

val chiselVersion = "6.5.0"

lazy val viterbi = (project in file("."))
  .settings(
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
    Test / javaOptions ++= Seq("-Xmx1g"),
    Test / parallelExecution := false
  )
