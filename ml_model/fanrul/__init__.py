"""Fan health and remaining-useful-life (RUL) pipeline for the DAQ recordings.

Modules, in the order the data flows through them:
  config    settings from config.toml
  runs      find runs in data/run_log.csv and load their files
  features  one row of features per time window of a run
  dataset   the feature table for all selected runs, with labels and RUL targets
  health    health index: distance from healthy runs at the same speed
  models    fault classifier and RUL regressor, evaluated by fan (or by run)
  degradation  RUL by extrapolating a health indicator's trend to a failure threshold (Bayesian
            exponential degradation model); needs no failed fans to predict
"""
