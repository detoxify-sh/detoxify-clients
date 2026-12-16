# The client uses java.net.http where the runtime has it and HttpURLConnection where it does
# not, which is Android. Nothing there is missing at run time.
-dontwarn java.net.http.**
