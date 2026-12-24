package limon

// CronJob periodically calling the limon Parquet export procedure via psql.
// Connection settings are read from libpq environment variables (PGHOST, PGPORT, PGDATABASE, PGUSER, PGPASSWORD, ...).
#ExportLogsCronJob: {
	#name:                          string | *"limon-export-logs"
	#namespace:                     string | *"observability"
	#schedule:                      string | *"0 * * * *"
	#time_zone?:                    string
	#concurrency_policy:            "Forbid" | "Allow" | "Replace" | *"Forbid"
	#starting_deadline_seconds:     int | *120
	#suspend:                       bool | *false
	#successful_jobs_history_limit: int | *2
	#failed_jobs_history_limit:     int | *1
	#backoff_limit:                 int | *0
	#active_deadline_seconds:       int | *1800
	#ttl_seconds_after_finished:    int | *600
	#restart_policy:                "Never" | "OnFailure" | *"Never"
	#container_name:                string | *"export-logs"
	#image:                         string | *"postgres:19"
	#image_pull_policy:             "Always" | "IfNotPresent" | "Never" | *"IfNotPresent"
	#max_chunks:                    int | *10
	#sql:                           string | *"CALL public.export_logs(a_max_chunks => \(#max_chunks));"
	#command:                       [...string] | *["psql"]
	#args:                          [...string] | *["-X", "-w", "-v", "ON_ERROR_STOP=1", "-c", #sql]
	#secret_name:                   string | *"limon-db"
	#env_from:                      [...{...}] | *[{secretRef: name: #secret_name}]
	#env:                           [...{...}] | *[]
	#resources: {...} | *{
		requests: {cpu: "50m", memory: "64Mi"}
		limits: memory: "128Mi"
	}

	// uid/gid 999 is the postgres user of the official Debian-based image.
	#security_context: {...} | *{
		allowPrivilegeEscalation: false
		readOnlyRootFilesystem:   true
		runAsNonRoot:             true
		runAsUser:                999
		runAsGroup:               999
		capabilities: drop: ["ALL"]
	}

	apiVersion: "batch/v1"
	kind:       "CronJob"
	metadata: {
		name:      #name
		namespace: #namespace
		...
	}
	spec: {
		schedule:                   #schedule
		concurrencyPolicy:          #concurrency_policy
		startingDeadlineSeconds:    #starting_deadline_seconds
		suspend:                    #suspend
		successfulJobsHistoryLimit: #successful_jobs_history_limit
		failedJobsHistoryLimit:     #failed_jobs_history_limit
		if #time_zone != _|_ {
			timeZone: #time_zone
		}
		jobTemplate: {
			spec: {
				backoffLimit:            #backoff_limit
				activeDeadlineSeconds:   #active_deadline_seconds
				ttlSecondsAfterFinished: #ttl_seconds_after_finished
				template: {
					spec: {
						restartPolicy: #restart_policy
						containers: [{
							name:            #container_name
							image:           #image
							imagePullPolicy: #image_pull_policy
							command:         #command
							args:            #args
							if len(#env_from) > 0 {
								envFrom: #env_from
							}
							if len(#env) > 0 {
								env: #env
							}
							resources:       #resources
							securityContext: #security_context
							...
						}]
						...
					}
					...
				}
				...
			}
			...
		}
		...
	}
	...
}
