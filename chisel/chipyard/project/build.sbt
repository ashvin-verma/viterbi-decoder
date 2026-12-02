// Keep the meta-build output out of the tree when VITERBI_BUILD_DIR is set.
sys.env.get("VITERBI_BUILD_DIR").toSeq.map(d => target := file(d) / "chipyard" / "project-target")
