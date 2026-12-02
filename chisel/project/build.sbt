// Keep the meta-build output next to the main one when VITERBI_BUILD_DIR is set.
sys.env.get("VITERBI_BUILD_DIR").toSeq.map(d => target := file(d) / "project-target")
